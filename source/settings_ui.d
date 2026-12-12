module settings_ui;

import config : APP_NAME, AppConfig, applyPreset, builtinPresets, findPreset;
import core.sys.windows.commdlg : GetOpenFileNameW, OFN_FILEMUSTEXIST, OFN_PATHMUSTEXIST, OPENFILENAMEW;
import core.sys.windows.winbase : GetModuleHandleW;
import core.sys.windows.windef : DWORD, HBRUSH, HFONT, HICON, HINSTANCE, HMENU, HWND, LPARAM, LRESULT, RECT, UINT, WPARAM;
import core.sys.windows.wingdi : CLIP_DEFAULT_PRECIS, CreateFontW, DEFAULT_CHARSET, DEFAULT_PITCH,
    DeleteObject, FW_NORMAL, OUT_DEFAULT_PRECIS;
import core.sys.windows.winuser;
import i18n : tr;
import std.algorithm.comparison : clamp;
import std.conv : to;
import std.string : strip, toLower;
import std.utf : toUTF16, toUTF16z, toUTF8;

private struct LangOption {
    string code;
    string labelEn;
    string labelRu;
}

private static immutable LangOption[] sourceLangOptions = [
    LangOption("auto",    "Auto (detect)", "Авто (автовыбор)"),
    LangOption("en",      "English (en)",  "Английский (en)"),
    LangOption("ru",      "Russian (ru)",  "Русский (ru)"),
    LangOption("ja",      "Japanese (ja)", "Японский (ja)"),
    LangOption("zh-Hans", "Chinese (zh)",  "Китайский (zh)"),
    LangOption("ko",      "Korean (ko)",   "Корейский (ko)"),
    LangOption("de",      "German (de)",   "Немецкий (de)"),
    LangOption("fr",      "French (fr)",   "Французский (fr)"),
    LangOption("es",      "Spanish (es)",  "Испанский (es)"),
    LangOption("uk",      "Ukrainian (uk)","Украинский (uk)"),
    LangOption("pl",      "Polish (pl)",   "Польский (pl)"),
];

private static immutable LangOption[] targetLangOptions = [
    LangOption("ru",      "Russian (ru)",  "Русский (ru)"),
    LangOption("en",      "English (en)",  "Английский (en)"),
    LangOption("uk",      "Ukrainian (uk)","Украинский (uk)"),
    LangOption("de",      "German (de)",   "Немецкий (de)"),
    LangOption("fr",      "French (fr)",   "Французский (fr)"),
    LangOption("es",      "Spanish (es)",  "Испанский (es)"),
    LangOption("ja",      "Japanese (ja)", "Японский (ja)"),
    LangOption("zh-Hans", "Chinese (zh)",  "Китайский (zh)"),
    LangOption("ko",      "Korean (ko)",   "Корейский (ko)"),
    LangOption("pl",      "Polish (pl)",   "Польский (pl)"),
];

private int findLangIndex(const(LangOption)[] opts, string code, int fallback = 0) {
    auto low = code.strip().toLower();
    foreach (i, ref o; opts) {
        if (o.code.toLower() == low) return cast(int) i;
    }
    return fallback;
}

private enum DWORD CLEARTYPE_QUALITY = 5;
private enum wstring SETTINGS_CLASS = "ProsvetSettingsWnd"w;

private static immutable string[] fontOptions = [
    "Segoe UI Variable Text",
    "Segoe UI",
    "Calibri",
    "Verdana",
    "Tahoma",
    "Arial",
    "Trebuchet MS",
    "Consolas",
    "Cambria",
    "Georgia",
];

private int findFontIndex(const(string)[] list, string fontName) {
    auto low = fontName.strip().toLower();
    foreach (i, f; list) {
        if (f.toLower() == low) return cast(int) i;
    }
    return 0;
}

private enum : int {
    IDC_OCR_ENGINE = 2001,
    IDC_SRC_LANG   = 2002,
    IDC_DST_LANG   = 2003,
    IDC_TR_ENGINE  = 2004,
    IDC_PRESET     = 2005,
    IDC_MODEL_PATH = 2006,
    IDC_BROWSE_MDL = 2007,
    IDC_USE_GPU    = 2008,
    IDC_UNLOAD_MIN = 2009,
    IDC_API_URL    = 2010,
    IDC_API_MODEL  = 2011,
    IDC_HK_SNIP    = 2012,
    IDC_HK_WIN     = 2013,
    IDC_HK_LIVE    = 2014,
    IDC_FONT_NAME  = 2015,
    IDC_OPACITY    = 2016,
    IDC_BLUR_BG    = 2017,
    IDC_UI_LANG    = 2018,
    IDC_BTN_DL     = 2019,
    IDC_BTN_SAVE   = 2020,
    IDC_BTN_CANCEL = 2021,
    IDC_DL_STATUS  = 2022,
    IDC_DL_BAR     = 2023,
    IDC_FONT_PREV  = 2024,
}

private enum UINT PBM_SETRANGE32 = WM_USER + 6;
private enum UINT PBM_SETPOS     = WM_USER + 2;

alias SettingsApplyCallback = void delegate(AppConfig newCfg);
alias SettingsDownloadCallback = void delegate(AppConfig currentCfg);

private struct SettingsState {
    HWND hwnd;
    HFONT font;
    HFONT previewFont;
    string[] activeFonts;
    AppConfig cfg;
    SettingsApplyCallback onApply;
    SettingsDownloadCallback onDownload;
    bool classReg;
}

private void updateFontPreview(HWND hwnd, string fontName) {
    HWND prev = GetDlgItem(hwnd, IDC_FONT_PREV);
    if (prev is null || fontName.length == 0) return;

    HFONT newFont = CreateFontW(-14, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
        OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, toUTF16z(fontName));
    if (newFont is null) return;

    SendMessageW(prev, WM_SETFONT, cast(WPARAM) newFont, 1);
    if (g_st.previewFont !is null) DeleteObject(g_st.previewFont);
    g_st.previewFont = newFont;
    InvalidateRect(prev, null, 1);
}

private __gshared SettingsState g_st;

private void setCtrlFont(HWND ctrl) {
    if (ctrl !is null && g_st.font !is null) {
        SendMessageW(ctrl, WM_SETFONT, cast(WPARAM) g_st.font, 1);
    }
}

private HWND addLabel(HWND parent, int x, int y, int w, int h, string text) {
    HWND ctrl = CreateWindowExW(0, "STATIC"w.ptr, toUTF16z(text),
        WS_CHILD | WS_VISIBLE | SS_LEFT, x, y, w, h, parent, null, null, null);
    setCtrlFont(ctrl);
    return ctrl;
}

private HWND addEdit(HWND parent, int id, int x, int y, int w, int h, string text) {
    HWND ctrl = CreateWindowExW(WS_EX_CLIENTEDGE, "EDIT"w.ptr, toUTF16z(text),
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
        x, y, w, h, parent, cast(HMENU) cast(size_t) id, null, null);
    setCtrlFont(ctrl);
    return ctrl;
}

private HWND addCombo(HWND parent, int id, int x, int y, int w, int dropH, const(string)[] items, int selIdx) {
    HWND ctrl = CreateWindowExW(0, "COMBOBOX"w.ptr, null,
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST | WS_VSCROLL,
        x, y, w, dropH, parent, cast(HMENU) cast(size_t) id, null, null);
    setCtrlFont(ctrl);
    foreach (item; items) {
        SendMessageW(ctrl, CB_ADDSTRING, 0, cast(LPARAM) toUTF16z(item));
    }
    if (selIdx >= 0 && selIdx < cast(int) items.length) {
        SendMessageW(ctrl, CB_SETCURSEL, cast(WPARAM) selIdx, 0);
    }
    return ctrl;
}

private HWND addCheck(HWND parent, int id, int x, int y, int w, int h, string text, bool checked) {
    HWND ctrl = CreateWindowExW(0, "BUTTON"w.ptr, toUTF16z(text),
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX,
        x, y, w, h, parent, cast(HMENU) cast(size_t) id, null, null);
    setCtrlFont(ctrl);
    SendMessageW(ctrl, BM_SETCHECK, checked ? BST_CHECKED : BST_UNCHECKED, 0);
    return ctrl;
}

private HWND addButton(HWND parent, int id, int x, int y, int w, int h, string text) {
    HWND ctrl = CreateWindowExW(0, "BUTTON"w.ptr, toUTF16z(text),
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON,
        x, y, w, h, parent, cast(HMENU) cast(size_t) id, null, null);
    setCtrlFont(ctrl);
    return ctrl;
}

private string getCtrlText(HWND parent, int id) {
    HWND c = GetDlgItem(parent, id);
    if (c is null) return "";
    int len = GetWindowTextLengthW(c);
    if (len <= 0) return "";
    auto buf = new wchar[len + 1];
    GetWindowTextW(c, buf.ptr, len + 1);
    return toUTF8(buf[0 .. len]).strip();
}

private int getComboSel(HWND parent, int id) {
    HWND c = GetDlgItem(parent, id);
    if (c is null) return -1;
    return cast(int) SendMessageW(c, CB_GETCURSEL, 0, 0);
}

private bool isChecked(HWND parent, int id) {
    HWND c = GetDlgItem(parent, id);
    if (c is null) return false;
    return SendMessageW(c, BM_GETCHECK, 0, 0) == BST_CHECKED;
}

private AppConfig readFormConfig(HWND hwnd, const ref AppConfig base) {
    AppConfig c = base;

    int ocrSel = getComboSel(hwnd, IDC_OCR_ENGINE);
    c.ocrEngine = (ocrSel == 1) ? "rapidocr" : "winrt";

    int srcSel = getComboSel(hwnd, IDC_SRC_LANG);
    if (srcSel >= 0 && srcSel < cast(int) sourceLangOptions.length) {
        c.sourceLang = sourceLangOptions[srcSel].code;
    }
    int dstSel = getComboSel(hwnd, IDC_DST_LANG);
    if (dstSel >= 0 && dstSel < cast(int) targetLangOptions.length) {
        c.targetLang = targetLangOptions[dstSel].code;
    }

    int trSel = getComboSel(hwnd, IDC_TR_ENGINE);
    if (trSel == 1) c.translatorEngine = "hybrid";
    else if (trSel == 2) c.translatorEngine = "openai";
    else c.translatorEngine = "llama";

    int preSel = getComboSel(hwnd, IDC_PRESET);
    if (preSel >= 0 && preSel < cast(int) builtinPresets.length) {
        c.modelPreset = builtinPresets[preSel].id;
    }

    auto mdl = getCtrlText(hwnd, IDC_MODEL_PATH);
    if (mdl.length > 0) c.modelPath = mdl;

    c.useGpu = isChecked(hwnd, IDC_USE_GPU);
    try {
        c.unloadTimeoutMin = clamp(to!int(getCtrlText(hwnd, IDC_UNLOAD_MIN)), 0, 120);
    } catch (Exception) {}

    c.localApiUrl = getCtrlText(hwnd, IDC_API_URL);
    c.localApiModel = getCtrlText(hwnd, IDC_API_MODEL);

    auto hkS = getCtrlText(hwnd, IDC_HK_SNIP);
    auto hkW = getCtrlText(hwnd, IDC_HK_WIN);
    auto hkL = getCtrlText(hwnd, IDC_HK_LIVE);
    if (hkS.length > 0) c.hotkeySnip = hkS;
    if (hkW.length > 0) c.hotkeyWindow = hkW;
    if (hkL.length > 0) c.hotkeyLive = hkL;

    int fontSel = getComboSel(hwnd, IDC_FONT_NAME);
    if (fontSel >= 0 && fontSel < cast(int) g_st.activeFonts.length) {
        c.fontName = g_st.activeFonts[fontSel];
    }
    try {
        c.overlayOpacity = clamp(to!int(getCtrlText(hwnd, IDC_OPACITY)), 100, 255);
    } catch (Exception) {}
    c.blurComplexBg = isChecked(hwnd, IDC_BLUR_BG);

    int uiSel = getComboSel(hwnd, IDC_UI_LANG);
    c.uiLanguage = (uiSel == 1) ? "en" : "ru";
    return c;
}

private string browseGgufFile(HWND owner) {
    wchar[512] fileBuf;
    fileBuf[] = 0;

    OPENFILENAMEW ofn;
    ofn.lStructSize = OPENFILENAMEW.sizeof;
    ofn.hwndOwner = owner;
    ofn.lpstrFilter = "GGUF Models (*.gguf)\0*.gguf\0All Files (*.*)\0*.*\0\0"w.ptr;
    ofn.lpstrFile = fileBuf.ptr;
    ofn.nMaxFile = cast(DWORD) fileBuf.length;
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;

    if (!GetOpenFileNameW(&ofn)) return "";
    size_t len = 0;
    while (len < fileBuf.length && fileBuf[len] != 0) ++len;
    return toUTF8(fileBuf[0 .. len]);
}

private extern (Windows) LRESULT settingsWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow {
    try {
        switch (msg) {
            case WM_COMMAND: {
                int id = cast(int)(wp & 0xFFFF);
                int code = cast(int)((wp >> 16) & 0xFFFF);

                if (id == IDC_PRESET && code == CBN_SELCHANGE) {
                    int sel = getComboSel(hwnd, IDC_PRESET);
                    if (sel >= 0 && sel < cast(int) builtinPresets.length) {
                        auto p = builtinPresets[sel];
                        if (p.modelFile.length > 0) {
                            SetWindowTextW(GetDlgItem(hwnd, IDC_MODEL_PATH), toUTF16z(p.modelFile));
                        }
                        if (p.engine == "openai") {
                            SendMessageW(GetDlgItem(hwnd, IDC_TR_ENGINE), CB_SETCURSEL, 2, 0);
                        } else {
                            SendMessageW(GetDlgItem(hwnd, IDC_TR_ENGINE), CB_SETCURSEL, 0, 0);
                        }
                    }
                    return 0;
                }

                if (id == IDC_FONT_NAME && code == CBN_SELCHANGE) {
                    int sel = getComboSel(hwnd, IDC_FONT_NAME);
                    if (sel >= 0 && sel < cast(int) g_st.activeFonts.length) {
                        updateFontPreview(hwnd, g_st.activeFonts[sel]);
                    }
                    return 0;
                }

                if (id == IDC_BROWSE_MDL) {
                    auto picked = browseGgufFile(hwnd);
                    if (picked.length > 0) {
                        SetWindowTextW(GetDlgItem(hwnd, IDC_MODEL_PATH), toUTF16z(picked));
                    }
                    return 0;
                }

                if (id == IDC_BTN_DL) {
                    auto cur = readFormConfig(hwnd, g_st.cfg);
                    if (g_st.onDownload !is null) g_st.onDownload(cur);
                    return 0;
                }

                if (id == IDC_BTN_SAVE) {
                    auto updated = readFormConfig(hwnd, g_st.cfg);
                    if (g_st.onApply !is null) g_st.onApply(updated);
                    DestroyWindow(hwnd);
                    return 0;
                }

                if (id == IDC_BTN_CANCEL) {
                    DestroyWindow(hwnd);
                    return 0;
                }
                break;
            }

            case WM_CLOSE:
                DestroyWindow(hwnd);
                return 0;

            case WM_DESTROY:
                g_st.hwnd = null;
                if (g_st.font !is null) {
                    DeleteObject(g_st.font);
                    g_st.font = null;
                }
                if (g_st.previewFont !is null) {
                    DeleteObject(g_st.previewFont);
                    g_st.previewFont = null;
                }
                return 0;

            default:
                break;
        }
    } catch (Throwable) {}
    return DefWindowProcW(hwnd, msg, wp, lp);
}

void openSettingsWindow(HWND parent, const ref AppConfig cfg,
                        SettingsApplyCallback onApply,
                        SettingsDownloadCallback onDownload) {
    if (g_st.hwnd !is null) {
        SetForegroundWindow(g_st.hwnd);
        return;
    }

    HINSTANCE hInst = GetModuleHandleW(null);
    if (!g_st.classReg) {
        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.lpfnWndProc = &settingsWndProc;
        wc.hInstance = hInst;
        wc.hCursor = LoadCursorW(null, IDC_ARROW);
        wc.hbrBackground = cast(HBRUSH)(COLOR_BTNFACE + 1);
        HICON appIco = LoadIconW(hInst, cast(const(wchar)*) 1);
        wc.hIcon = appIco !is null ? appIco : LoadIconW(null, IDI_APPLICATION);
        wc.lpszClassName = SETTINGS_CLASS.ptr;
        RegisterClassExW(&wc);
        g_st.classReg = true;
    }

    g_st.cfg = cfg;
    g_st.onApply = onApply;
    g_st.onDownload = onDownload;
    g_st.font = CreateFontW(-14, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
        OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, "Segoe UI"w.ptr);

    enum int W = 540;
    enum int H = 648;
    int sx = (GetSystemMetrics(SM_CXSCREEN) - W) / 2;
    int sy = (GetSystemMetrics(SM_CYSCREEN) - H) / 2;

    string title = APP_NAME ~ " — " ~ tr("Settings", "Настройки");
    HWND hwnd = CreateWindowExW(
        WS_EX_DLGMODALFRAME,
        SETTINGS_CLASS.ptr,
        toUTF16z(title),
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU,
        sx, sy, W, H,
        parent, null, hInst, null
    );
    if (hwnd is null) return;
    g_st.hwnd = hwnd;

    int y = 16;
    enum int lx = 18;
    enum int rx = 185;
    enum int rw = 325;
    enum int row = 32;

    // OCR & Languages
    addLabel(hwnd, lx, y + 3, 160, 20, tr("OCR Engine:", "Движок OCR:"));
    addCombo(hwnd, IDC_OCR_ENGINE, rx, y, rw, 120,
        ["Windows.Media.Ocr (WinRT)", "RapidOCR (ONNX, games/manga)"],
        cfg.ocrEngine == "rapidocr" ? 1 : 0);
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Source / Target Lang:", "Язык исходн. / перевод:"));
    string[] srcLabels;
    foreach (ref o; sourceLangOptions) srcLabels ~= tr(o.labelEn, o.labelRu);
    string[] dstLabels;
    foreach (ref o; targetLangOptions) dstLabels ~= tr(o.labelEn, o.labelRu);
    addCombo(hwnd, IDC_SRC_LANG, rx, y, 150, 220, srcLabels, findLangIndex(sourceLangOptions, cfg.sourceLang, 1));
    addLabel(hwnd, rx + 154, y + 3, 18, 20, "→");
    addCombo(hwnd, IDC_DST_LANG, rx + 175, y, 150, 220, dstLabels, findLangIndex(targetLangOptions, cfg.targetLang, 0));
    y += row + 6;

    // Translator & Model
    addLabel(hwnd, lx, y + 3, 160, 20, tr("Translator Mode:", "Режим переводчика:"));
    int trIdx = cfg.translatorEngine == "hybrid" ? 1 : (cfg.translatorEngine == "openai" ? 2 : 0);
    addCombo(hwnd, IDC_TR_ENGINE, rx, y, rw, 120,
        [tr("Local llama.cpp (GGUF)", "Локальный llama.cpp (GGUF)"),
         tr("Hybrid (llama.cpp + local API fallback)", "Комбинированный (llama.cpp + резерв API)"),
         tr("External local API (Ollama / LM Studio)", "Внешний локальный API (Ollama / LM Studio)")],
        trIdx);
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Model Preset:", "Пресет модели:"));
    string[] presetLabels;
    int preIdx = 0;
    foreach (i, ref p; builtinPresets) {
        presetLabels ~= tr(p.labelEn, p.labelRu);
        if (p.id == cfg.modelPreset) preIdx = cast(int) i;
    }
    addCombo(hwnd, IDC_PRESET, rx, y, rw, 140, presetLabels, preIdx);
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("GGUF Model Path:", "Путь к GGUF модели:"));
    addEdit(hwnd, IDC_MODEL_PATH, rx, y, rw - 42, 24, cfg.modelPath);
    addButton(hwnd, IDC_BROWSE_MDL, rx + rw - 36, y, 36, 24, "...");
    y += row;

    addCheck(hwnd, IDC_USE_GPU, rx, y + 2, 180, 22, tr("Use GPU (Vulkan)", "Использовать GPU (Vulkan)"), cfg.useGpu);
    addLabel(hwnd, rx + 185, y + 3, 85, 20, tr("Unload (min):", "Выгруз (мин):"));
    addEdit(hwnd, IDC_UNLOAD_MIN, rx + 275, y, 50, 24, to!string(cfg.unloadTimeoutMin));
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Local API URL:", "URL локального API:"));
    addEdit(hwnd, IDC_API_URL, rx, y, rw, 24, cfg.localApiUrl);
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Local API Model:", "Модель локального API:"));
    addEdit(hwnd, IDC_API_MODEL, rx, y, rw, 24, cfg.localApiModel);
    y += row + 6;

    // Hotkeys
    addLabel(hwnd, lx, y + 3, 160, 20, tr("Hotkeys (Snip/Win/Live):", "Хоткеи (Обл/Окно/Live):"));
    addEdit(hwnd, IDC_HK_SNIP, rx, y, 102, 24, cfg.hotkeySnip);
    addEdit(hwnd, IDC_HK_WIN,  rx + 111, y, 102, 24, cfg.hotkeyWindow);
    addEdit(hwnd, IDC_HK_LIVE, rx + 222, y, 103, 24, cfg.hotkeyLive);
    y += row + 6;

    // Overlay style + font picker with live preview
    g_st.activeFonts = fontOptions.dup;
    bool foundCustom = false;
    foreach (f; g_st.activeFonts) {
        if (f.toLower() == cfg.fontName.strip().toLower()) { foundCustom = true; break; }
    }
    if (!foundCustom && cfg.fontName.strip().length > 0) {
        g_st.activeFonts = [cfg.fontName.strip()] ~ g_st.activeFonts;
    }
    int fontIdx = findFontIndex(g_st.activeFonts, cfg.fontName);

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Overlay Font / Opacity:", "Шрифт / Прозрачность:"));
    addCombo(hwnd, IDC_FONT_NAME, rx, y, 220, 220, g_st.activeFonts, fontIdx);
    addEdit(hwnd, IDC_OPACITY,   rx + 230, y, 95, 24, to!string(cfg.overlayOpacity));
    y += row;

    HWND prevLbl = CreateWindowExW(WS_EX_CLIENTEDGE, "STATIC"w.ptr,
        toUTF16z(tr("Hello! How does it look? (123)",
                    "Привет! Как выглядит шрифт? (123)")),
        WS_CHILD | WS_VISIBLE | SS_CENTER | SS_CENTERIMAGE,
        rx, y, rw, 28, hwnd, cast(HMENU) cast(size_t) IDC_FONT_PREV, null, null);
    if (prevLbl !is null && fontIdx >= 0 && fontIdx < cast(int) g_st.activeFonts.length) {
        updateFontPreview(hwnd, g_st.activeFonts[fontIdx]);
    }
    y += 36;

    addCheck(hwnd, IDC_BLUR_BG, rx, y + 2, rw, 22,
        tr("Blur textured / game backgrounds", "Размывать пёстрый фон (для игр и картинок)"),
        cfg.blurComplexBg);
    y += row;

    addLabel(hwnd, lx, y + 3, 160, 20, tr("Interface Language:", "Язык интерфейса:"));
    addCombo(hwnd, IDC_UI_LANG, rx, y, 140, 100, ["Русский (RU)", "English (EN)"],
        cfg.uiLanguage == "en" ? 1 : 0);
    y += row + 10;

    // Embedded download status label + progress bar
    HWND stLbl = CreateWindowExW(0, "STATIC"w.ptr,
        toUTF16z(tr("Ready", "Готово")),
        WS_CHILD | WS_VISIBLE | SS_LEFT,
        lx, y, W - 46, 20, hwnd, cast(HMENU) cast(size_t) IDC_DL_STATUS, null, null);
    setCtrlFont(stLbl);
    y += 22;

    HWND progBar = CreateWindowExW(0, "msctls_progress32"w.ptr, null,
        WS_CHILD | WS_VISIBLE,
        lx, y, W - 46, 16, hwnd, cast(HMENU) cast(size_t) IDC_DL_BAR, null, null);
    if (progBar !is null) {
        SendMessageW(progBar, PBM_SETRANGE32, 0, 100);
        SendMessageW(progBar, PBM_SETPOS, 0, 0);
    }
    y += 28;

    // Bottom action buttons
    addButton(hwnd, IDC_BTN_DL,     lx, y, 195, 30, tr("Download Model & Runtime", "Скачать модель и llama.cpp"));
    addButton(hwnd, IDC_BTN_SAVE,   W - 216, y, 94, 30, tr("Save", "Сохранить"));
    addButton(hwnd, IDC_BTN_CANCEL, W - 114, y, 94, 30, tr("Cancel", "Отмена"));

    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
}

/// Updates the embedded progress bar and status label inside the Settings window (if open).
void updateSettingsDownloadProgress(string statusText, int percent, bool downloading) {
    if (g_st.hwnd is null) return;
    HWND lbl = GetDlgItem(g_st.hwnd, IDC_DL_STATUS);
    if (lbl !is null && statusText.length > 0) {
        SetWindowTextW(lbl, toUTF16z(statusText));
    }
    HWND bar = GetDlgItem(g_st.hwnd, IDC_DL_BAR);
    if (bar !is null && percent >= 0) {
        SendMessageW(bar, PBM_SETPOS, cast(WPARAM) clamp(percent, 0, 100), 0);
    }
    HWND btn = GetDlgItem(g_st.hwnd, IDC_BTN_DL);
    if (btn !is null) {
        EnableWindow(btn, downloading ? 0 : 1);
    }
}
