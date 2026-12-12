module overlay;

import core.stdc.string : memcpy;
import core.sys.windows.winbase : GetModuleHandleW;
import core.sys.windows.windef : BOOL, BYTE, COLORREF, DWORD, HDC, HGDIOBJ, HINSTANCE, HWND,
    LPARAM, LRESULT, POINT, SIZE, UINT, WPARAM;
import core.sys.windows.wingdi : AC_SRC_ALPHA, AC_SRC_OVER, BI_RGB, BITMAPINFO, BITMAPINFOHEADER,
    BLENDFUNCTION, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, DIB_RGB_COLORS,
    SelectObject;
import core.sys.windows.winuser : CreateWindowExW, DefWindowProcW, DestroyWindow, GetDC,
    HWND_TOPMOST, RegisterClassExW, ReleaseDC, SetWindowPos, ShowWindow, SPI_GETWORKAREA,
    SW_HIDE, SW_SHOWNOACTIVATE, SWP_NOACTIVATE, SWP_SHOWWINDOW, SystemParametersInfoW,
    ULW_ALPHA, UpdateLayeredWindow, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP;
import core.sys.windows.windef : RECT;

private {
    struct HudRectF { float X, Y, Width, Height; }
    extern (Windows) {
        BOOL SetWindowDisplayAffinity(HWND hWnd, DWORD dwAffinity);
        int GdipCreateBitmapFromScan0(int w, int h, int stride, int fmt, ubyte* scan0, void** bmp);
        int GdipGetImageGraphicsContext(void* img, void** g);
        int GdipSetSmoothingMode(void* g, int mode);
        int GdipSetTextRenderingHint(void* g, int mode);
        int GdipCreateSolidFill(uint color, void** brush);
        int GdipDeleteBrush(void* brush);
        int GdipCreatePen1(uint color, float width, int unit, void** pen);
        int GdipDeletePen(void* pen);
        int GdipCreatePath(int mode, void** path);
        int GdipAddPathArc(void* path, float x, float y, float w, float h, float startA, float sweepA);
        int GdipClosePathFigure(void* path);
        int GdipFillPath(void* g, void* brush, void* path);
        int GdipDrawPath(void* g, void* pen, void* path);
        int GdipDeletePath(void* path);
        int GdipCreateFontFamilyFromName(const(wchar)* name, void* col, void** fam);
        int GdipDeleteFontFamily(void* fam);
        int GdipCreateFont(void* fam, float sz, int style, int unit, void** font);
        int GdipDeleteFont(void* font);
        int GdipCreateStringFormat(int attr, ushort lang, void** fmt);
        int GdipSetStringFormatAlign(void* fmt, int align_);
        int GdipSetStringFormatLineAlign(void* fmt, int align_);
        int GdipDeleteStringFormat(void* fmt);
        int GdipFillRectangle(void* g, void* brush, float x, float y, float w, float h);
        int GdipDrawString(void* g, const(wchar)* s, int len, void* font, const(HudRectF)* rc, void* fmt, void* brush);
        int GdipDeleteGraphics(void* g);
        int GdipDisposeImage(void* img);
    }
}

private enum DWORD WDA_EXCLUDEFROMCAPTURE = 0x00000011;
private enum wstring OVERLAY_CLASS = "ProsvetOverlayWnd"w;

private extern (Windows) LRESULT overlayWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow {
    return DefWindowProcW(hwnd, msg, wp, lp);
}

class TranslationOverlay {
    private HWND hwnd;
    private bool visible;
    private static bool classRegistered;

    bool create() {
        if (hwnd !is null) return true;
        HINSTANCE hInst = GetModuleHandleW(null);

        if (!classRegistered) {
            WNDCLASSEXW wc;
            wc.cbSize = WNDCLASSEXW.sizeof;
            wc.lpfnWndProc = &overlayWndProc;
            wc.hInstance = hInst;
            wc.lpszClassName = OVERLAY_CLASS.ptr;
            RegisterClassExW(&wc);
            classRegistered = true;
        }

        DWORD exStyle = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
        hwnd = CreateWindowExW(
            exStyle,
            OVERLAY_CLASS.ptr,
            "Prosvet Overlay"w.ptr,
            WS_POPUP,
            0, 0, 1, 1,
            null, null, hInst, null
        );
        if (hwnd is null) return false;

        // Critical: exclude overlay from screen capture so Live mode doesn't capture its own translation!
        SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE);
        return true;
    }

    void destroy() {
        if (hwnd !is null) {
            DestroyWindow(hwnd);
            hwnd = null;
            visible = false;
        }
    }

    bool isVisible() const nothrow @nogc {
        return visible;
    }

    void hide() {
        if (hwnd !is null && visible) {
            ShowWindow(hwnd, SW_HIDE);
            visible = false;
        }
    }

    /// Presents a top-down premultiplied ARGB buffer at screen coordinates (screenX, screenY).
    bool present(int screenX, int screenY, int width, int height, const(ubyte)[] premulBgra) {
        if (width <= 0 || height <= 0 || premulBgra.length != cast(size_t) width * height * 4) {
            return false;
        }
        if (!create()) return false;

        HDC hdcScreen = GetDC(null);
        if (hdcScreen is null) return false;
        scope (exit) ReleaseDC(null, hdcScreen);

        HDC hdcMem = CreateCompatibleDC(hdcScreen);
        if (hdcMem is null) return false;
        scope (exit) DeleteDC(hdcMem);

        BITMAPINFO bmi;
        bmi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        bmi.bmiHeader.biWidth = width;
        bmi.bmiHeader.biHeight = -height; // top-down
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        void* bits = null;
        auto hbm = CreateDIBSection(hdcMem, &bmi, DIB_RGB_COLORS, &bits, null, 0);
        if (hbm is null || bits is null) return false;
        scope (exit) DeleteObject(hbm);

        memcpy(bits, premulBgra.ptr, premulBgra.length);

        HGDIOBJ oldObj = SelectObject(hdcMem, hbm);
        scope (exit) SelectObject(hdcMem, oldObj);

        POINT ptDst = POINT(screenX, screenY);
        POINT ptSrc = POINT(0, 0);
        SIZE sz = SIZE(width, height);
        BLENDFUNCTION bf;
        bf.BlendOp = AC_SRC_OVER;
        bf.BlendFlags = 0;
        bf.SourceConstantAlpha = 255;
        bf.AlphaFormat = AC_SRC_ALPHA;

        SetWindowPos(hwnd, HWND_TOPMOST, screenX, screenY, width, height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        BOOL ok = UpdateLayeredWindow(hwnd, hdcScreen, &ptDst, &sz, hdcMem, &ptSrc, 0, &bf, ULW_ALPHA);
        if (ok) {
            ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            visible = true;
        }
        return ok != 0;
    }

    /// Shows a centered bottom HUD pill (Shepot-style) with optional progress bar (0..100, or -1 for none).
    bool presentBottomHud(string text, bool isWarning = false, int progressPct = -1) {
        import capture : ensureGdiplus;
        import std.algorithm.comparison : clamp, max;
        import std.utf : toUTF16;

        ensureGdiplus();

        auto wtext = toUTF16(text);
        int pillW = clamp(cast(int)(wtext.length * 9 + 48), 300, 620);
        int pillH = progressPct >= 0 ? 48 : 40;

        RECT work;
        if (!SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0)) {
            work = RECT(0, 0, 1920, 1040);
        }
        int sx = work.left + (work.right - work.left - pillW) / 2;
        int sy = work.bottom - pillH - 22;

        auto buf = new ubyte[cast(size_t) pillW * pillH * 4];

        void* bmp = null;
        if (GdipCreateBitmapFromScan0(pillW, pillH, pillW * 4, 0xE200B, buf.ptr, &bmp) != 0 || bmp is null)
            return false;
        scope (exit) GdipDisposeImage(bmp);

        void* g = null;
        if (GdipGetImageGraphicsContext(bmp, &g) != 0 || g is null) return false;
        scope (exit) GdipDeleteGraphics(g);

        GdipSetSmoothingMode(g, 4);
        GdipSetTextRenderingHint(g, 3);

        void* path = null;
        if (GdipCreatePath(0, &path) == 0 && path !is null) {
            scope (exit) GdipDeletePath(path);
            float x = 1.5f, y = 1.5f, w = pillW - 3.0f, h = pillH - 3.0f, d = 18.0f;
            GdipAddPathArc(path, x, y, d, d, 180, 90);
            GdipAddPathArc(path, x + w - d, y, d, d, 270, 90);
            GdipAddPathArc(path, x + w - d, y + h - d, d, d, 0, 90);
            GdipAddPathArc(path, x, y + h - d, d, d, 90, 90);
            GdipClosePathFigure(path);

            uint bgCol = isWarning ? 0xF22D1C1Au : 0xF0161B26u;
            uint borderCol = isWarning ? 0xFFFF7A59u : 0xFF56B8FFu;

            void* bgBrush = null;
            if (GdipCreateSolidFill(bgCol, &bgBrush) == 0 && bgBrush !is null) {
                scope (exit) GdipDeleteBrush(bgBrush);
                GdipFillPath(g, bgBrush, path);
            }
            void* pen = null;
            if (GdipCreatePen1(borderCol, 1.5f, 2, &pen) == 0 && pen !is null) {
                scope (exit) GdipDeletePen(pen);
                GdipDrawPath(g, pen, path);
            }
        }

        void* fam = null;
        if (GdipCreateFontFamilyFromName("Segoe UI\0"w.ptr, null, &fam) == 0 && fam !is null) {
            scope (exit) GdipDeleteFontFamily(fam);
            void* font = null;
            if (GdipCreateFont(fam, 14.0f, 1, 2, &font) == 0 && font !is null) {
                scope (exit) GdipDeleteFont(font);
                void* fmt = null;
                GdipCreateStringFormat(0, 0, &fmt);
                scope (exit) if (fmt !is null) GdipDeleteStringFormat(fmt);
                if (fmt !is null) {
                    GdipSetStringFormatAlign(fmt, 1);     // Center
                    GdipSetStringFormatLineAlign(fmt, 1); // Middle
                }
                void* fgBrush = null;
                uint fgCol = isWarning ? 0xFFFFE4DCu : 0xFFF2F6FFu;
                if (GdipCreateSolidFill(fgCol, &fgBrush) == 0 && fgBrush !is null) {
                    scope (exit) GdipDeleteBrush(fgBrush);
                    float textH = progressPct >= 0 ? (pillH - 12.0f) : cast(float) pillH;
                    HudRectF rc = HudRectF(10, 0, pillW - 20, textH);
                    GdipDrawString(g, wtext.ptr, cast(int) wtext.length, font, &rc, fmt, fgBrush);
                }
            }
        }

        // Draw crisp progress bar along bottom of HUD pill when progressPct in 0..100
        if (progressPct >= 0) {
            int pct = clamp(progressPct, 0, 100);
            float bx = 14.0f;
            float by = pillH - 10.0f;
            float bw = pillW - 28.0f;
            float bh = 4.0f;

            void* trackBrush = null;
            if (GdipCreateSolidFill(0xFF2B3448u, &trackBrush) == 0 && trackBrush !is null) {
                scope (exit) GdipDeleteBrush(trackBrush);
                GdipFillRectangle(g, trackBrush, bx, by, bw, bh);
            }
            if (pct > 0) {
                void* fillBrush = null;
                if (GdipCreateSolidFill(0xFF56B8FFu, &fillBrush) == 0 && fillBrush !is null) {
                    scope (exit) GdipDeleteBrush(fillBrush);
                    GdipFillRectangle(g, fillBrush, bx, by, bw * (pct / 100.0f), bh);
                }
            }
        }

        return present(sx, sy, pillW, pillH, buf);
    }
}
