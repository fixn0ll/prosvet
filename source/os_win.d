module os_win;

import core.stdc.string : memcpy;
import core.sys.windows.shellapi : NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE,
    NIM_MODIFY, NOTIFYICONDATAW, Shell_NotifyIconW, ShellExecuteW;
import core.sys.windows.winbase : GetModuleHandleW, GetProcAddress, LoadLibraryW;
import core.sys.windows.windef : BOOL, COLORREF, DWORD, HBRUSH, HCURSOR, HDC, HHOOK, HICON, HINSTANCE,
    HMENU, HMODULE, HWND, LPARAM, LRESULT, POINT, RECT, UINT, WPARAM;
import core.sys.windows.wingdi : CreatePen, CreateSolidBrush, DeleteObject, FillRect,
    GetStockObject, NULL_BRUSH, PS_SOLID, Rectangle, RGB, SelectObject;
import core.sys.windows.winuser;
import i18n : tr;
import ocr_engine : RectI;
import std.algorithm.comparison : max, min;
import std.string : split, strip, toUpper;
import std.utf : toUTF16, toUTF16z;

enum UINT WM_TRAYICON = WM_APP + 1;
enum UINT WM_PROSVET_OVERLAY_DONE = WM_APP + 2;
enum UINT WM_PROSVET_DOWNLOAD_DONE = WM_APP + 3;
enum UINT WM_PROSVET_DOWNLOAD_PROGRESS = WM_APP + 4;
enum UINT WM_PROSVET_DISMISS = WM_APP + 5;

enum int HK_SNIP   = 1;
enum int HK_WINDOW = 2;
enum int HK_LIVE   = 3;
enum int HK_CLEAR  = 4;

enum UINT IDM_SNIP      = 1001;
enum UINT IDM_WINDOW    = 1002;
enum UINT IDM_LIVE      = 1003;
enum UINT IDM_CLEAR     = 1004;
enum UINT IDM_SETTINGS  = 1005;
enum UINT IDM_DOWNLOAD  = 1006;
enum UINT IDM_OPEN_DIR  = 1007;
enum UINT IDM_UPDATE    = 1008;
enum UINT IDM_EXIT      = 1009;

private enum UINT MOD_NOREPEAT_FLAG = 0x4000;

/// Enables Per-Monitor V2 DPI awareness dynamically so screen coords match 1:1 on 125%/150% displays.
void enablePerMonitorDpiAwareness() {
    HMODULE u32 = LoadLibraryW("user32.dll"w.ptr);
    if (u32 is null) return;
    alias FnSetDpiCtx = extern (Windows) BOOL function(void* ctx);
    auto fn = cast(FnSetDpiCtx) GetProcAddress(u32, "SetProcessDpiAwarenessContext");
    if (fn !is null) {
        // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (HANDLE)-4
        fn(cast(void*) cast(ptrdiff_t) -4);
    }
}

/// Parses hotkey strings like "Alt+Q", "Ctrl+Shift+T", "F9" into Win32 modifiers + VK code.
bool parseHotkey(string spec, out UINT mods, out UINT vk) {
    mods = MOD_NOREPEAT_FLAG;
    vk = 0;
    if (spec.strip().length == 0) return false;

    foreach (rawPart; spec.split('+')) {
        auto p = rawPart.strip().toUpper();
        if (p == "ALT") mods |= MOD_ALT;
        else if (p == "CTRL" || p == "CONTROL") mods |= MOD_CONTROL;
        else if (p == "SHIFT") mods |= MOD_SHIFT;
        else if (p == "WIN") mods |= MOD_WIN;
        else if (p.length == 1 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= '0' && p[0] <= '9'))) {
            vk = cast(UINT) p[0];
        } else if (p.length >= 2 && p[0] == 'F') {
            import std.conv : to;
            try {
                int fnum = to!int(p[1 .. $]);
                if (fnum >= 1 && fnum <= 12) vk = cast(UINT)(VK_F1 + fnum - 1);
            } catch (Exception) {}
        } else if (p == "ESC" || p == "ESCAPE") {
            vk = VK_ESCAPE;
        }
    }
    return vk != 0;
}

void openFolderInExplorer(string dirPath) {
    ShellExecuteW(null, "open"w.ptr, toUTF16z(dirPath), null, null, SW_SHOWNORMAL);
}

void showInfoMessage(HWND parent, string title, string text) {
    MessageBoxW(parent, toUTF16z(text), toUTF16z(title), MB_OK | MB_ICONINFORMATION);
}

// ============================================================================
// System Tray helper
// ============================================================================

struct TrayIcon {
    private NOTIFYICONDATAW nid;
    private bool added;

    void add(HWND hwnd, string tooltip) {
        nid = NOTIFYICONDATAW.init;
        nid.cbSize = NOTIFYICONDATAW.sizeof;
        nid.hWnd = hwnd;
        nid.uID = 1;
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid.uCallbackMessage = WM_TRAYICON;
        HICON appIco = LoadIconW(GetModuleHandleW(null), cast(const(wchar)*) 1);
        nid.hIcon = appIco !is null ? appIco : LoadIconW(null, IDI_APPLICATION);
        setTipText(tooltip);
        added = Shell_NotifyIconW(NIM_ADD, &nid) != 0;
    }

    void updateTooltip(string tooltip) {
        if (!added) return;
        setTipText(tooltip);
        Shell_NotifyIconW(NIM_MODIFY, &nid);
    }

    void remove() {
        if (!added) return;
        Shell_NotifyIconW(NIM_DELETE, &nid);
        added = false;
    }

    private void setTipText(string tooltip) {
        auto w = toUTF16(tooltip);
        size_t n = min(w.length, nid.szTip.length - 1);
        nid.szTip[] = 0;
        if (n > 0) nid.szTip[0 .. n] = w[0 .. n];
    }
}

void showTrayMenu(HWND hwnd, bool liveActive, bool overlayVisible, string hkSnip, string hkWin, string hkLive) {
    HMENU menu = CreatePopupMenu();
    if (menu is null) return;
    scope (exit) DestroyMenu(menu);

    void addItem(UINT id, string label, UINT flags = MF_STRING) {
        AppendMenuW(menu, flags, id, toUTF16z(label));
    }

    addItem(IDM_SNIP, tr("Translate Region", "Перевести область") ~ "\t" ~ hkSnip);
    addItem(IDM_WINDOW, tr("Translate Active Window", "Перевести активное окно") ~ "\t" ~ hkWin);
    addItem(IDM_LIVE,
        (liveActive ? tr("Stop Live Region", "Остановить Live-область") : tr("Live Region (Auto)", "Live-область (Авто)")) ~ "\t" ~ hkLive,
        MF_STRING | (liveActive ? MF_CHECKED : 0));
    addItem(IDM_CLEAR, tr("Hide Overlay", "Скрыть оверлей") ~ "\tEsc",
        MF_STRING | (overlayVisible ? 0 : MF_GRAYED));

    AppendMenuW(menu, MF_SEPARATOR, 0, null);
    addItem(IDM_SETTINGS, tr("Settings...", "Настройки..."));
    addItem(IDM_DOWNLOAD, tr("Download Model & llama.cpp...", "Скачать модель и llama.cpp..."));
    addItem(IDM_OPEN_DIR, tr("Open Data Folder", "Открыть папку данных"));
    addItem(IDM_UPDATE, tr("Check for Updates...", "Проверить обновления..."));
    AppendMenuW(menu, MF_SEPARATOR, 0, null);
    addItem(IDM_EXIT, tr("Exit", "Выход"));

    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(hwnd);
    TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, null);
    PostMessageW(hwnd, WM_NULL, 0, 0);
}

// ============================================================================
// Interactive Screen Region Snipping Selector
// ============================================================================

private {
    enum wstring SNIP_CLASS = "ProsvetSnipOverlay"w;
    __gshared bool g_snipClassReg = false;
    __gshared bool g_snipDone = false;
    __gshared bool g_snipCancelled = false;
    __gshared bool g_snipDragging = false;
    __gshared int g_snipX0, g_snipY0, g_snipX1, g_snipY1;
    __gshared int g_virtX, g_virtY;

    extern (Windows) LRESULT snipWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow {
        switch (msg) {
            case WM_SETCURSOR:
                SetCursor(LoadCursorW(null, IDC_CROSS));
                return 1;
            case WM_KEYDOWN:
                if (wp == VK_ESCAPE) {
                    g_snipCancelled = true;
                    g_snipDone = true;
                    DestroyWindow(hwnd);
                    return 0;
                }
                break;
            case WM_RBUTTONDOWN:
                g_snipCancelled = true;
                g_snipDone = true;
                DestroyWindow(hwnd);
                return 0;
            case WM_LBUTTONDOWN:
                g_snipDragging = true;
                g_snipX0 = cast(short)(lp & 0xFFFF);
                g_snipY0 = cast(short)((lp >> 16) & 0xFFFF);
                g_snipX1 = g_snipX0;
                g_snipY1 = g_snipY0;
                SetCapture(hwnd);
                InvalidateRect(hwnd, null, 1);
                return 0;
            case WM_MOUSEMOVE:
                if (g_snipDragging) {
                    g_snipX1 = cast(short)(lp & 0xFFFF);
                    g_snipY1 = cast(short)((lp >> 16) & 0xFFFF);
                    InvalidateRect(hwnd, null, 1);
                }
                return 0;
            case WM_LBUTTONUP:
                if (g_snipDragging) {
                    g_snipDragging = false;
                    ReleaseCapture();
                    g_snipX1 = cast(short)(lp & 0xFFFF);
                    g_snipY1 = cast(short)((lp >> 16) & 0xFFFF);
                    g_snipDone = true;
                    DestroyWindow(hwnd);
                }
                return 0;
            case WM_PAINT: {
                PAINTSTRUCT ps;
                HDC hdc = BeginPaint(hwnd, &ps);
                RECT rc;
                GetClientRect(hwnd, &rc);
                HBRUSH bg = CreateSolidBrush(RGB(12, 14, 18));
                FillRect(hdc, &rc, bg);
                DeleteObject(bg);

                if (g_snipDragging) {
                    int lx = min(g_snipX0, g_snipX1);
                    int ly = min(g_snipY0, g_snipY1);
                    int rx = max(g_snipX0, g_snipX1);
                    int ry = max(g_snipY0, g_snipY1);

                    // Bright selection highlight + crisp border
                    RECT selRc = RECT(lx, ly, rx, ry);
                    HBRUSH selFill = CreateSolidBrush(RGB(60, 120, 210));
                    FillRect(hdc, &selRc, selFill);
                    DeleteObject(selFill);

                    auto pen = CreatePen(PS_SOLID, 2, RGB(255, 255, 255));
                    auto oldPen = SelectObject(hdc, pen);
                    auto oldBrush = SelectObject(hdc, GetStockObject(NULL_BRUSH));
                    Rectangle(hdc, lx, ly, rx, ry);
                    SelectObject(hdc, oldBrush);
                    SelectObject(hdc, oldPen);
                    DeleteObject(pen);
                }
                EndPaint(hwnd, &ps);
                return 0;
            }
            default:
                break;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

/// Shows a fullscreen translucent region selector; returns empty RectI if cancelled.
RectI selectScreenRegion() {
    HINSTANCE hInst = GetModuleHandleW(null);
    if (!g_snipClassReg) {
        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.lpfnWndProc = &snipWndProc;
        wc.hInstance = hInst;
        wc.hCursor = LoadCursorW(null, IDC_CROSS);
        wc.lpszClassName = SNIP_CLASS.ptr;
        RegisterClassExW(&wc);
        g_snipClassReg = true;
    }

    g_virtX = GetSystemMetrics(SM_XVIRTUALSCREEN);
    g_virtY = GetSystemMetrics(SM_YVIRTUALSCREEN);
    int virtW = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    int virtH = GetSystemMetrics(SM_CYVIRTUALSCREEN);

    g_snipDone = false;
    g_snipCancelled = false;
    g_snipDragging = false;
    g_snipX0 = g_snipY0 = g_snipX1 = g_snipY1 = 0;

    HWND hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
        SNIP_CLASS.ptr,
        "Prosvet Snip"w.ptr,
        WS_POPUP,
        g_virtX, g_virtY, virtW, virtH,
        null, null, hInst, null
    );
    if (hwnd is null) return RectI();

    SetLayeredWindowAttributes(hwnd, 0, 85, LWA_ALPHA);
    ShowWindow(hwnd, SW_SHOW);
    SetForegroundWindow(hwnd);
    UpdateWindow(hwnd);

    MSG msg;
    while (!g_snipDone && GetMessageW(&msg, null, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g_snipCancelled) return RectI();

    int lx = min(g_snipX0, g_snipX1);
    int ly = min(g_snipY0, g_snipY1);
    int w = max(g_snipX0, g_snipX1) - lx;
    int h = max(g_snipY0, g_snipY1) - ly;
    if (w < 12 || h < 12) return RectI();

    return RectI(g_virtX + lx, g_virtY + ly, w, h);
}

// ============================================================================
// Auto-dismiss low-level input hooks (active ONLY while static overlay is visible)
// ============================================================================

private {
    __gshared HHOOK g_mouseHook = null;
    __gshared HHOOK g_kbdHook = null;
    __gshared HWND g_dismissTarget = null;
    __gshared DWORD g_dismissArmedTick = 0;

    extern (Windows) DWORD GetTickCount() nothrow;

    bool isModifierKey(DWORD vk) nothrow @nogc {
        return vk == VK_SHIFT || vk == VK_LSHIFT || vk == VK_RSHIFT ||
               vk == VK_CONTROL || vk == VK_LCONTROL || vk == VK_RCONTROL ||
               vk == VK_MENU || vk == VK_LMENU || vk == VK_RMENU ||
               vk == VK_LWIN || vk == VK_RWIN;
    }

    extern (Windows) LRESULT dismissMouseProc(int nCode, WPARAM wp, LPARAM lp) nothrow {
        if (nCode >= 0 && g_dismissTarget !is null) {
            if (wp == WM_LBUTTONDOWN || wp == WM_RBUTTONDOWN || wp == WM_MBUTTONDOWN ||
                wp == WM_MOUSEWHEEL || wp == WM_MOUSEHWHEEL) {
                if (GetTickCount() - g_dismissArmedTick >= 200) {
                    PostMessageW(g_dismissTarget, WM_PROSVET_DISMISS, 0, 0);
                }
            }
        }
        return CallNextHookEx(g_mouseHook, nCode, wp, lp);
    }

    extern (Windows) LRESULT dismissKbdProc(int nCode, WPARAM wp, LPARAM lp) nothrow {
        if (nCode >= 0 && g_dismissTarget !is null) {
            if (wp == WM_KEYDOWN || wp == WM_SYSKEYDOWN) {
                auto kb = cast(const(KBDLLHOOKSTRUCT)*) lp;
                if (kb !is null && !isModifierKey(kb.vkCode)) {
                    if (GetTickCount() - g_dismissArmedTick >= 250) {
                        PostMessageW(g_dismissTarget, WM_PROSVET_DISMISS, 0, 0);
                    }
                }
            }
        }
        return CallNextHookEx(g_kbdHook, nCode, wp, lp);
    }
}

void setAutoDismissHooks(HWND targetHwnd, bool enable) {
    if (enable) {
        g_dismissTarget = targetHwnd;
        g_dismissArmedTick = GetTickCount();
        HINSTANCE hInst = GetModuleHandleW(null);
        if (g_mouseHook is null) {
            g_mouseHook = SetWindowsHookExW(WH_MOUSE_LL, &dismissMouseProc, hInst, 0);
        }
        if (g_kbdHook is null) {
            g_kbdHook = SetWindowsHookExW(WH_KEYBOARD_LL, &dismissKbdProc, hInst, 0);
        }
    } else {
        if (g_mouseHook !is null) {
            UnhookWindowsHookEx(g_mouseHook);
            g_mouseHook = null;
        }
        if (g_kbdHook !is null) {
            UnhookWindowsHookEx(g_kbdHook);
            g_kbdHook = null;
        }
        g_dismissTarget = null;
    }
}

unittest {
    UINT mods, vk;
    assert(parseHotkey("Alt+Q", mods, vk));
    assert((mods & MOD_ALT) != 0 && vk == 'Q');
    assert(parseHotkey("Ctrl+Shift+F9", mods, vk));
    assert((mods & MOD_CONTROL) != 0 && (mods & MOD_SHIFT) != 0 && vk == VK_F9);
}
