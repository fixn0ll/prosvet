module ocr_winrt;

import capture : CapturedImage;
import core.stdc.string : memcpy;
import core.sys.windows.winbase : FreeLibrary, GetProcAddress, LoadLibraryW, Sleep;
import core.sys.windows.basetyps : GUID;
import core.sys.windows.windef : HMODULE, HRESULT, UINT, ULONG;
import ocr_engine : OcrEngine, OcrLine, RectI;
import std.algorithm.comparison : max, min;
import std.algorithm.searching : startsWith;
import std.math : ceil, floor;
import std.string : strip, toLower;
import std.utf : toUTF16, toUTF8;

// Pure-D WinRT COM binding for Windows.Media.Ocr (zero C++ compiler / external DLL needed).
// All IIDs and vtable layouts verified against Windows SDK 10.0.26100.0 winrt headers.

private {
    alias HSTRING = void*;
    struct HSTRING_HEADER {
        ubyte[24] reserved; // 24 bytes on x64
    }

    struct WinRtRect {
        float X;
        float Y;
        float Width;
        float Height;
    }

    enum int RO_INIT_MULTITHREADED = 1;
    enum int BitmapPixelFormat_Bgra8 = 87;
    enum int AsyncStatus_Started = 0;
    enum int AsyncStatus_Completed = 1;

    static immutable GUID IID_IOcrEngineStatics = GUID(
        0x5bffa85a, 0x3384, 0x3540, [0x99, 0x40, 0x69, 0x91, 0x20, 0xd4, 0x28, 0xa8]
    );
    static immutable GUID IID_ISoftwareBitmapStatics = GUID(
        0xdf0385db, 0x672f, 0x4a9d, [0x80, 0x6e, 0xc2, 0x44, 0x2f, 0x34, 0x3e, 0x86]
    );
    static immutable GUID IID_IBufferFactory = GUID(
        0x71af914d, 0xc10f, 0x484b, [0xbc, 0x50, 0x14, 0xbc, 0x62, 0x3b, 0x3a, 0x27]
    );
    static immutable GUID IID_IBufferByteAccess = GUID(
        0x905a0fef, 0xbc53, 0x11df, [0x8c, 0x49, 0x00, 0x1e, 0x4f, 0xc6, 0x86, 0xda]
    );
    static immutable GUID IID_ILanguageFactory = GUID(
        0x9b0252ac, 0x0c27, 0x44f8, [0xb7, 0x92, 0x97, 0x93, 0xfb, 0x66, 0xc6, 0x3e]
    );
    static immutable GUID IID_IAsyncInfo = GUID(
        0x00000036, 0x0000, 0x0000, [0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46]
    );

    extern (Windows) {
        alias FnRoInitialize = HRESULT function(int initType);
        alias FnRoGetActivationFactory = HRESULT function(HSTRING activatableClassId, const(GUID)* iid, void** factory);
        alias FnWindowsCreateStringReference = HRESULT function(const(wchar)* sourceString, UINT length, HSTRING_HEADER* header, HSTRING* str);
        alias FnWindowsGetStringRawBuffer = const(wchar)* function(HSTRING str, UINT* length);
        alias FnWindowsDeleteString = HRESULT function(HSTRING str);

        // Generic COM / IInspectable vtable helpers
        alias FnQI = HRESULT function(void* self, const(GUID)* riid, void** ppv) nothrow;
        alias FnRelease = ULONG function(void* self) nothrow;
    }

    struct ComObj {
        void** vtbl;
    }

    void comRelease(void* obj) nothrow {
        if (obj is null) return;
        auto c = cast(ComObj*) obj;
        auto fn = cast(FnRelease) c.vtbl[2];
        fn(obj);
    }

    HRESULT comQI(void* obj, const(GUID)* iid, void** outPtr) nothrow {
        auto c = cast(ComObj*) obj;
        auto fn = cast(FnQI) c.vtbl[0];
        return fn(obj, iid, outPtr);
    }

    struct WinRtApi {
        HMODULE combase;
        FnRoInitialize RoInitialize;
        FnRoGetActivationFactory RoGetActivationFactory;
        FnWindowsCreateStringReference WindowsCreateStringReference;
        FnWindowsGetStringRawBuffer WindowsGetStringRawBuffer;
        FnWindowsDeleteString WindowsDeleteString;
        bool loaded;
    }

    __gshared WinRtApi g_rt;

    bool ensureWinRt() {
        if (g_rt.loaded) return true;
        g_rt.combase = LoadLibraryW("combase.dll"w.ptr);
        if (g_rt.combase is null) return false;

        g_rt.RoInitialize = cast(FnRoInitialize) GetProcAddress(g_rt.combase, "RoInitialize");
        g_rt.RoGetActivationFactory = cast(FnRoGetActivationFactory) GetProcAddress(g_rt.combase, "RoGetActivationFactory");
        g_rt.WindowsCreateStringReference = cast(FnWindowsCreateStringReference) GetProcAddress(g_rt.combase, "WindowsCreateStringReference");
        g_rt.WindowsGetStringRawBuffer = cast(FnWindowsGetStringRawBuffer) GetProcAddress(g_rt.combase, "WindowsGetStringRawBuffer");
        g_rt.WindowsDeleteString = cast(FnWindowsDeleteString) GetProcAddress(g_rt.combase, "WindowsDeleteString");

        if (!g_rt.RoInitialize || !g_rt.RoGetActivationFactory ||
            !g_rt.WindowsCreateStringReference || !g_rt.WindowsGetStringRawBuffer || !g_rt.WindowsDeleteString) {
            return false;
        }

        // S_OK (0), S_FALSE (1), or RPC_E_CHANGED_MODE (0x80010106) are all fine
        g_rt.RoInitialize(RO_INIT_MULTITHREADED);
        g_rt.loaded = true;
        return true;
    }

    string hstringToD(HSTRING hs) {
        if (hs is null) return "";
        UINT len = 0;
        const(wchar)* ptr = g_rt.WindowsGetStringRawBuffer(hs, &len);
        if (ptr is null || len == 0) return "";
        return toUTF8(ptr[0 .. len]);
    }

    HRESULT getFactory(wstring className, const(GUID)* iid, void** outFactory) {
        HSTRING_HEADER hdr;
        HSTRING hs;
        auto hr = g_rt.WindowsCreateStringReference(className.ptr, cast(UINT) className.length, &hdr, &hs);
        if (hr < 0) return hr;
        return g_rt.RoGetActivationFactory(hs, iid, outFactory);
    }

    // Vtable slot callers (IInspectable has 6 methods: 0..5)
    extern (Windows) {
        // IBufferFactory: slot 6 = Create(UINT32 capacity, IBuffer** value)
        alias FnBufferCreate = HRESULT function(void* self, UINT capacity, void** outBuf);
        // IBuffer: slot 6 = get_Capacity, 7 = get_Length, 8 = put_Length
        alias FnBufferPutLength = HRESULT function(void* self, UINT len);
        // IBufferByteAccess (inherits IUnknown, 3 methods): slot 3 = Buffer(ubyte** value)
        alias FnBufferGetBytes = HRESULT function(void* self, ubyte** outPtr);
        // ISoftwareBitmapStatics: slot 6 = Copy, 7 = Convert, 8 = ConvertWithAlpha, 9 = CreateCopyFromBuffer
        alias FnCreateCopyFromBuffer = HRESULT function(void* self, void* ibuf, int fmt, int width, int height, void** outBmp);
        // ILanguageFactory: slot 6 = CreateLanguage(HSTRING tag, ILanguage** result)
        alias FnCreateLanguage = HRESULT function(void* self, HSTRING tag, void** outLang);
        // IOcrEngineStatics: slot 6 = get_MaxImageDimension, 7 = get_AvailableRecognizerLanguages,
        //                    8 = IsLanguageSupported, 9 = TryCreateFromLanguage, 10 = TryCreateFromUserProfileLanguages
        alias FnGetAvailLangs = HRESULT function(void* self, void** outVec);
        alias FnTryCreateFromLanguage = HRESULT function(void* self, void* lang, void** outEngine);
        alias FnTryCreateFromUserProfile = HRESULT function(void* self, void** outEngine);
        // ILanguage: slot 6 = get_LanguageTag(HSTRING* value)
        alias FnLangGetTag = HRESULT function(void* self, HSTRING* outTag);
        // IOcrEngine: slot 6 = RecognizeAsync(ISoftwareBitmap* bmp, IAsyncOperation<OcrResult>** op)
        alias FnRecognizeAsync = HRESULT function(void* self, void* bmp, void** outOp);
        // IAsyncInfo: slot 6 = get_Id, 7 = get_Status
        alias FnAsyncGetStatus = HRESULT function(void* self, int* outStatus);
        // IAsyncOperation<OcrResult>: slot 6 = put_Completed, 7 = get_Completed, 8 = GetResults
        alias FnAsyncGetResults = HRESULT function(void* self, void** outResult);
        // IOcrResult: slot 6 = get_Lines, 7 = get_TextAngle, 8 = get_Text
        alias FnResultGetLines = HRESULT function(void* self, void** outLines);
        // IVectorView<T>: slot 6 = GetAt(UINT32 idx, T** outItem), 7 = get_Size(UINT32* outSize)
        alias FnVecGetAt = HRESULT function(void* self, UINT idx, void** outItem);
        alias FnVecGetSize = HRESULT function(void* self, UINT* outSize);
        // IOcrLine: slot 6 = get_Words, 7 = get_Text
        alias FnLineGetWords = HRESULT function(void* self, void** outWords);
        alias FnLineGetText = HRESULT function(void* self, HSTRING* outText);
        // IOcrWord: slot 6 = get_BoundingRect(WinRtRect* outRect), 7 = get_Text
        alias FnWordGetRect = HRESULT function(void* self, WinRtRect* outRect);
    }
}

class WinRtOcrEngine : OcrEngine {
    override string name() {
        return "Windows.Media.Ocr (WinRT)";
    }

    override bool isAvailable() {
        if (!ensureWinRt()) return false;
        void* factory = null;
        auto hr = getFactory("Windows.Media.Ocr.OcrEngine"w, &IID_IOcrEngineStatics, &factory);
        if (hr < 0 || factory is null) return false;
        comRelease(factory);
        return true;
    }

    override OcrLine[] recognize(const ref CapturedImage img, string langTag) {
        OcrLine[] result;
        if (!img.valid() || !ensureWinRt()) return result;

        // 1. Create IBuffer and copy BGRA bytes
        void* bufFactory = null;
        if (getFactory("Windows.Storage.Streams.Buffer"w, &IID_IBufferFactory, &bufFactory) < 0 || bufFactory is null)
            return result;
        scope (exit) comRelease(bufFactory);

        UINT byteCount = cast(UINT) img.bgra.length;
        void* ibuf = null;
        auto fnBufCreate = cast(FnBufferCreate)(cast(ComObj*) bufFactory).vtbl[6];
        if (fnBufCreate(bufFactory, byteCount, &ibuf) < 0 || ibuf is null) return result;
        scope (exit) comRelease(ibuf);

        void* byteAccess = null;
        if (comQI(ibuf, &IID_IBufferByteAccess, &byteAccess) < 0 || byteAccess is null) return result;
        scope (exit) comRelease(byteAccess);

        ubyte* dstPtr = null;
        auto fnGetBytes = cast(FnBufferGetBytes)(cast(ComObj*) byteAccess).vtbl[3];
        if (fnGetBytes(byteAccess, &dstPtr) < 0 || dstPtr is null) return result;
        memcpy(dstPtr, img.bgra.ptr, byteCount);

        auto fnPutLen = cast(FnBufferPutLength)(cast(ComObj*) ibuf).vtbl[8];
        if (fnPutLen(ibuf, byteCount) < 0) return result;

        // 2. Create SoftwareBitmap from buffer (Bgra8)
        void* bmpStatics = null;
        if (getFactory("Windows.Graphics.Imaging.SoftwareBitmap"w, &IID_ISoftwareBitmapStatics, &bmpStatics) < 0 || bmpStatics is null)
            return result;
        scope (exit) comRelease(bmpStatics);

        void* softBmp = null;
        auto fnCreateBmp = cast(FnCreateCopyFromBuffer)(cast(ComObj*) bmpStatics).vtbl[9];
        if (fnCreateBmp(bmpStatics, ibuf, BitmapPixelFormat_Bgra8, img.width, img.height, &softBmp) < 0 || softBmp is null)
            return result;
        scope (exit) comRelease(softBmp);

        // 3. Create OcrEngine for requested language (or fallback to user profile languages)
        void* ocrStatics = null;
        if (getFactory("Windows.Media.Ocr.OcrEngine"w, &IID_IOcrEngineStatics, &ocrStatics) < 0 || ocrStatics is null)
            return result;
        scope (exit) comRelease(ocrStatics);

        void* ocrEngine = createEngineForLang(ocrStatics, langTag);
        if (ocrEngine is null) return result;
        scope (exit) comRelease(ocrEngine);

        // 4. Call RecognizeAsync and wait for completion
        void* asyncOp = null;
        auto fnRecog = cast(FnRecognizeAsync)(cast(ComObj*) ocrEngine).vtbl[6];
        if (fnRecog(ocrEngine, softBmp, &asyncOp) < 0 || asyncOp is null) return result;
        scope (exit) comRelease(asyncOp);

        void* asyncInfo = null;
        if (comQI(asyncOp, &IID_IAsyncInfo, &asyncInfo) < 0 || asyncInfo is null) return result;
        scope (exit) comRelease(asyncInfo);

        auto fnStatus = cast(FnAsyncGetStatus)(cast(ComObj*) asyncInfo).vtbl[7];
        int status = AsyncStatus_Started;
        // WinRT OCR completes in 10-50ms; poll with short 1ms sleep up to 5s
        for (int iter = 0; iter < 5000; ++iter) {
            if (fnStatus(asyncInfo, &status) < 0) return result;
            if (status != AsyncStatus_Started) break;
            Sleep(1);
        }
        if (status != AsyncStatus_Completed) return result;

        void* ocrResult = null;
        auto fnGetRes = cast(FnAsyncGetResults)(cast(ComObj*) asyncOp).vtbl[8];
        if (fnGetRes(asyncOp, &ocrResult) < 0 || ocrResult is null) return result;
        scope (exit) comRelease(ocrResult);

        // 5. Extract OcrLines and union their OcrWord bounding rects
        void* linesVec = null;
        auto fnGetLines = cast(FnResultGetLines)(cast(ComObj*) ocrResult).vtbl[6];
        if (fnGetLines(ocrResult, &linesVec) < 0 || linesVec is null) return result;
        scope (exit) comRelease(linesVec);

        UINT lineCount = 0;
        auto fnLinesSize = cast(FnVecGetSize)(cast(ComObj*) linesVec).vtbl[7];
        auto fnLinesAt = cast(FnVecGetAt)(cast(ComObj*) linesVec).vtbl[6];
        if (fnLinesSize(linesVec, &lineCount) < 0) return result;

        for (UINT i = 0; i < lineCount; ++i) {
            void* lineObj = null;
            if (fnLinesAt(linesVec, i, &lineObj) < 0 || lineObj is null) continue;
            scope (exit) comRelease(lineObj);

            HSTRING hsText = null;
            auto fnLineText = cast(FnLineGetText)(cast(ComObj*) lineObj).vtbl[7];
            if (fnLineText(lineObj, &hsText) < 0 || hsText is null) continue;
            auto text = hstringToD(hsText).strip();
            g_rt.WindowsDeleteString(hsText);
            if (text.length == 0) continue;

            void* wordsVec = null;
            auto fnGetWords = cast(FnLineGetWords)(cast(ComObj*) lineObj).vtbl[6];
            if (fnGetWords(lineObj, &wordsVec) < 0 || wordsVec is null) continue;
            scope (exit) comRelease(wordsVec);

            UINT wordCount = 0;
            auto fnWordsSize = cast(FnVecGetSize)(cast(ComObj*) wordsVec).vtbl[7];
            auto fnWordsAt = cast(FnVecGetAt)(cast(ComObj*) wordsVec).vtbl[6];
            if (fnWordsSize(wordsVec, &wordCount) < 0 || wordCount == 0) continue;

            float minX = 1e9f, minY = 1e9f, maxX = -1e9f, maxY = -1e9f;
            for (UINT w = 0; w < wordCount; ++w) {
                void* wordObj = null;
                if (fnWordsAt(wordsVec, w, &wordObj) < 0 || wordObj is null) continue;
                scope (exit) comRelease(wordObj);

                WinRtRect wr;
                auto fnWordRect = cast(FnWordGetRect)(cast(ComObj*) wordObj).vtbl[6];
                if (fnWordRect(wordObj, &wr) == 0) {
                    minX = min(minX, wr.X);
                    minY = min(minY, wr.Y);
                    maxX = max(maxX, wr.X + wr.Width);
                    maxY = max(maxY, wr.Y + wr.Height);
                }
            }

            if (maxX > minX && maxY > minY) {
                int rx = max(0, cast(int) floor(minX));
                int ry = max(0, cast(int) floor(minY));
                int rw = min(img.width - rx, cast(int) ceil(maxX) - rx);
                int rh = min(img.height - ry, cast(int) ceil(maxY) - ry);
                if (rw > 0 && rh > 0) {
                    result ~= OcrLine(RectI(rx, ry, rw, rh), text);
                }
            }
        }

        return result;
    }

    string[] availableLanguages() {
        string[] tags;
        if (!ensureWinRt()) return tags;
        void* ocrStatics = null;
        if (getFactory("Windows.Media.Ocr.OcrEngine"w, &IID_IOcrEngineStatics, &ocrStatics) < 0 || ocrStatics is null)
            return tags;
        scope (exit) comRelease(ocrStatics);

        void* langsVec = null;
        auto fnAvail = cast(FnGetAvailLangs)(cast(ComObj*) ocrStatics).vtbl[7];
        if (fnAvail(ocrStatics, &langsVec) < 0 || langsVec is null) return tags;
        scope (exit) comRelease(langsVec);

        UINT count = 0;
        auto fnSize = cast(FnVecGetSize)(cast(ComObj*) langsVec).vtbl[7];
        auto fnAt = cast(FnVecGetAt)(cast(ComObj*) langsVec).vtbl[6];
        if (fnSize(langsVec, &count) < 0) return tags;

        for (UINT i = 0; i < count; ++i) {
            void* langObj = null;
            if (fnAt(langsVec, i, &langObj) < 0 || langObj is null) continue;
            scope (exit) comRelease(langObj);

            HSTRING hs = null;
            auto fnTag = cast(FnLangGetTag)(cast(ComObj*) langObj).vtbl[6];
            if (fnTag(langObj, &hs) == 0 && hs !is null) {
                tags ~= hstringToD(hs);
                g_rt.WindowsDeleteString(hs);
            }
        }
        return tags;
    }

    private void* createEngineForLang(void* ocrStatics, string langTag) {
        auto wanted = langTag.strip().toLower();
        if (wanted.length > 0 && wanted != "auto") {
            // 1. Match exact or prefix (e.g. "en" -> "en-US") against installed Windows OCR languages
            void* langsVec = null;
            auto fnAvail = cast(FnGetAvailLangs)(cast(ComObj*) ocrStatics).vtbl[7];
            if (fnAvail(ocrStatics, &langsVec) == 0 && langsVec !is null) {
                scope (exit) comRelease(langsVec);
                UINT count = 0;
                auto fnSize = cast(FnVecGetSize)(cast(ComObj*) langsVec).vtbl[7];
                auto fnAt = cast(FnVecGetAt)(cast(ComObj*) langsVec).vtbl[6];
                if (fnSize(langsVec, &count) == 0) {
                    void* prefixMatch = null;
                    scope (exit) if (prefixMatch !is null) comRelease(prefixMatch);

                    for (UINT i = 0; i < count; ++i) {
                        void* langObj = null;
                        if (fnAt(langsVec, i, &langObj) < 0 || langObj is null) continue;

                        HSTRING hs = null;
                        auto fnTag = cast(FnLangGetTag)(cast(ComObj*) langObj).vtbl[6];
                        string tag;
                        if (fnTag(langObj, &hs) == 0 && hs !is null) {
                            tag = hstringToD(hs).toLower();
                            g_rt.WindowsDeleteString(hs);
                        }

                        if (tag == wanted) {
                            void* eng = null;
                            auto fnTryLang = cast(FnTryCreateFromLanguage)(cast(ComObj*) ocrStatics).vtbl[9];
                            auto hr = fnTryLang(ocrStatics, langObj, &eng);
                            comRelease(langObj);
                            if (hr == 0 && eng !is null) return eng;
                        } else if (prefixMatch is null && tag.startsWith(wanted ~ "-")) {
                            prefixMatch = langObj; // transfer ownership to scope(exit)
                        } else {
                            comRelease(langObj);
                        }
                    }

                    if (prefixMatch !is null) {
                        void* eng = null;
                        auto fnTryLang = cast(FnTryCreateFromLanguage)(cast(ComObj*) ocrStatics).vtbl[9];
                        if (fnTryLang(ocrStatics, prefixMatch, &eng) == 0 && eng !is null) {
                            return eng;
                        }
                    }
                }
            }
        }

        // Fallback to user profile languages
        void* eng = null;
        auto fnTryProfile = cast(FnTryCreateFromUserProfile)(cast(ComObj*) ocrStatics).vtbl[10];
        if (fnTryProfile(ocrStatics, &eng) == 0 && eng !is null) {
            return eng;
        }
        return null;
    }
}
