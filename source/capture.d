module capture;

import core.stdc.string : memcpy;
import core.sys.windows.basetyps : GUID;
import core.sys.windows.windef : BOOL, DWORD, HDC, HGDIOBJ, HWND, INT, LPVOID, RECT, UINT;
import core.sys.windows.wingdi : BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CAPTUREBLT,
    CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, DIB_RGB_COLORS,
    GetDIBits, SelectObject, SRCCOPY;
import core.sys.windows.winuser : GetDC, GetForegroundWindow, GetSystemMetrics, GetWindowRect,
    ReleaseDC, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN;
import std.utf : toUTF16z;

struct CapturedImage {
    int x = 0;       // screen X origin
    int y = 0;       // screen Y origin
    int width = 0;
    int height = 0;
    ubyte[] bgra;    // top-down 32-bit BGRA (width * height * 4)

    bool valid() const nothrow @nogc {
        return width > 0 && height > 0 && bgra.length == cast(size_t) width * height * 4;
    }
}

private extern (Windows) {
    int DwmGetWindowAttribute(HWND hwnd, DWORD dwAttribute, void* pvAttribute, DWORD cbAttribute);
}

private enum DWORD DWMWA_EXTENDED_FRAME_BOUNDS = 9;

/// Captures a rectangular region of the virtual desktop in top-down BGRA format.
CapturedImage captureRect(int x, int y, int w, int h) {
    CapturedImage img;
    if (w <= 0 || h <= 0) return img;

    HDC hdcScreen = GetDC(null);
    if (hdcScreen is null) return img;
    scope (exit) ReleaseDC(null, hdcScreen);

    HDC hdcMem = CreateCompatibleDC(hdcScreen);
    if (hdcMem is null) return img;
    scope (exit) DeleteDC(hdcMem);

    auto hbm = CreateCompatibleBitmap(hdcScreen, w, h);
    if (hbm is null) return img;
    scope (exit) DeleteObject(hbm);

    HGDIOBJ oldObj = SelectObject(hdcMem, hbm);
    scope (exit) SelectObject(hdcMem, oldObj);

    if (!BitBlt(hdcMem, 0, 0, w, h, hdcScreen, x, y, SRCCOPY | CAPTUREBLT)) {
        return img;
    }

    BITMAPINFO bmi;
    bmi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h; // negative = top-down DIB
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    auto buf = new ubyte[cast(size_t) w * h * 4];
    int lines = GetDIBits(hdcMem, hbm, 0, cast(UINT) h, buf.ptr, &bmi, DIB_RGB_COLORS);
    if (lines != h) return img;

    // Ensure opaque alpha for WinRT OCR & inpainting
    for (size_t i = 3; i < buf.length; i += 4) {
        buf[i] = 255;
    }

    img.x = x;
    img.y = y;
    img.width = w;
    img.height = h;
    img.bgra = buf;
    return img;
}

/// Captures the entire virtual screen (all monitors).
CapturedImage captureFullScreen() {
    int x = GetSystemMetrics(SM_XVIRTUALSCREEN);
    int y = GetSystemMetrics(SM_YVIRTUALSCREEN);
    int w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    int h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    return captureRect(x, y, w, h);
}

/// Captures the currently focused foreground window.
CapturedImage captureActiveWindow() {
    HWND hwnd = GetForegroundWindow();
    if (hwnd is null) return captureFullScreen();

    RECT rc;
    if (DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &rc, RECT.sizeof) != 0) {
        if (!GetWindowRect(hwnd, &rc)) return captureFullScreen();
    }
    int w = rc.right - rc.left;
    int h = rc.bottom - rc.top;
    if (w <= 0 || h <= 0) return captureFullScreen();
    return captureRect(rc.left, rc.top, w, h);
}

/// Fast sampled FNV-1a 64-bit hash for Live mode change detection.
ulong computeRegionHash(const ref CapturedImage img) nothrow @nogc {
    if (!img.valid()) return 0;
    ulong h = 14695981039346656037UL;
    // Sample every 4th pixel on X and Y, quantized to top 5 bits per channel to ignore tiny noise
    int stepX = img.width > 64 ? 4 : 1;
    int stepY = img.height > 64 ? 4 : 1;
    for (int y = 0; y < img.height; y += stepY) {
        size_t row = cast(size_t) y * img.width * 4;
        for (int x = 0; x < img.width; x += stepX) {
            size_t idx = row + cast(size_t) x * 4;
            uint packed = ((img.bgra[idx] & 0xF8) << 16) |
                          ((img.bgra[idx + 1] & 0xF8) << 8) |
                          (img.bgra[idx + 2] & 0xF8);
            h ^= packed;
            h *= 1099511628211UL;
        }
    }
    return h;
}

// ============================================================================
// GDI+ helpers for loading/saving PNG/BMP/JPG (used by --image CLI & tests)
// ============================================================================

private {
    struct GdiplusStartupInput {
        uint GdiplusVersion = 1;
        void* DebugEventCallback = null;
        BOOL SuppressBackgroundThread = 0;
        BOOL SuppressExternalCodecs = 0;
    }

    struct GpRect {
        INT X, Y, Width, Height;
    }

    struct GpBitmapData {
        UINT Width;
        UINT Height;
        INT Stride;
        INT PixelFormat;
        void* Scan0;
        size_t Reserved;
    }

    enum INT PixelFormat32bppARGB = 0x26200A;
    enum UINT ImageLockModeRead = 1;
    enum UINT ImageLockModeWrite = 2;

    // PNG encoder CLSID: {557CF406-1A04-11D3-9A73-0000F81EF32E}
    static immutable GUID CLSID_PngEncoder = GUID(
        0x557CF406, 0x1A04, 0x11D3,
        [0x9A, 0x73, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E]
    );

    extern (Windows) {
        int GdiplusStartup(size_t* token, const(GdiplusStartupInput)* input, void* output);
        void GdiplusShutdown(size_t token);
        int GdipCreateBitmapFromFile(const(wchar)* filename, void** bitmap);
        int GdipCreateBitmapFromScan0(INT width, INT height, INT stride, INT format, ubyte* scan0, void** bitmap);
        int GdipGetImageWidth(void* image, UINT* width);
        int GdipGetImageHeight(void* image, UINT* height);
        int GdipBitmapLockBits(void* bitmap, const(GpRect)* rect, UINT flags, INT format, GpBitmapData* lockedBitmapData);
        int GdipBitmapUnlockBits(void* bitmap, GpBitmapData* lockedBitmapData);
        int GdipSaveImageToFile(void* image, const(wchar)* filename, const(GUID)* clsidEncoder, void* encoderParams);
        int GdipDisposeImage(void* image);
    }

    __gshared size_t g_gdipToken = 0;
}

void ensureGdiplus() {
    if (g_gdipToken != 0) return;
    GdiplusStartupInput input;
    GdiplusStartup(&g_gdipToken, &input, null);
}

void shutdownGdiplus() {
    if (g_gdipToken != 0) {
        GdiplusShutdown(g_gdipToken);
        g_gdipToken = 0;
    }
}

/// Loads any PNG/JPG/BMP image from disk into a top-down BGRA CapturedImage.
CapturedImage loadImageFile(string path) {
    CapturedImage img;
    ensureGdiplus();

    void* bmp = null;
    if (GdipCreateBitmapFromFile(toUTF16z(path), &bmp) != 0 || bmp is null) {
        return img;
    }
    scope (exit) GdipDisposeImage(bmp);

    UINT w = 0, h = 0;
    GdipGetImageWidth(bmp, &w);
    GdipGetImageHeight(bmp, &h);
    if (w == 0 || h == 0) return img;

    GpRect rc = GpRect(0, 0, cast(INT) w, cast(INT) h);
    GpBitmapData bd;
    if (GdipBitmapLockBits(bmp, &rc, ImageLockModeRead, PixelFormat32bppARGB, &bd) != 0) {
        return img;
    }
    scope (exit) GdipBitmapUnlockBits(bmp, &bd);

    auto buf = new ubyte[cast(size_t) w * h * 4];
    auto src = cast(const(ubyte)*) bd.Scan0;
    for (UINT y = 0; y < h; ++y) {
        memcpy(&buf[cast(size_t) y * w * 4], src + cast(ptrdiff_t) y * bd.Stride, cast(size_t) w * 4);
    }

    img.width = cast(int) w;
    img.height = cast(int) h;
    img.bgra = buf;
    return img;
}

/// Saves a top-down BGRA CapturedImage to a PNG file.
bool saveImagePng(string path, const ref CapturedImage img) {
    if (!img.valid()) return false;
    ensureGdiplus();

    void* bmp = null;
    auto mutableCopy = img.bgra.dup;
    if (GdipCreateBitmapFromScan0(img.width, img.height, img.width * 4, PixelFormat32bppARGB, mutableCopy.ptr, &bmp) != 0 || bmp is null) {
        return false;
    }
    scope (exit) GdipDisposeImage(bmp);

    return GdipSaveImageToFile(bmp, toUTF16z(path), &CLSID_PngEncoder, null) == 0;
}

unittest {
    CapturedImage img;
    img.width = 4;
    img.height = 4;
    img.bgra = new ubyte[4 * 4 * 4];
    img.bgra[] = 128;
    auto h1 = computeRegionHash(img);
    img.bgra[0] = 200;
    auto h2 = computeRegionHash(img);
    assert(h1 != 0 && h1 != h2);
}
