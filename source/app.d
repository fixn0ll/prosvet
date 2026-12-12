module app;

import bootstrap : ensureAssets, hasAllAssets;
import capture : CapturedImage, captureActiveWindow, captureRect, computeRegionHash,
    loadImageFile, saveImagePng, shutdownGdiplus;
import config : APP_NAME, APP_VERSION, AppConfig, configFilePath, getDataDir, loadConfig,
    normalizeTranslatorEngine, saveConfig;
import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.sync.mutex : Mutex;
import core.sys.windows.winbase : CloseHandle, CreateMutexW, GetLastError,
    GetModuleHandleW;
import core.sys.windows.winerror : ERROR_ALREADY_EXISTS;
import core.sys.windows.windef : HANDLE, HINSTANCE, HWND, LPARAM, LRESULT, UINT, WPARAM;
import core.sys.windows.winuser;
import core.thread : Thread;
import i18n : setUiLanguage, tr;
import inpaint : renderOverlayBlocks, RenderOptions;
import layout : groupOcrLines;
import ocr_engine : OcrEngine, RectI, TextBlock;
import ocr_rapid : RapidOcrEngine;
import ocr_winrt : WinRtOcrEngine;
import os_win;
import overlay : TranslationOverlay;
import settings_ui : openSettingsWindow, updateSettingsDownloadProgress;
import std.algorithm.searching : startsWith;
import std.path : stripExtension;
import std.stdio : stdout, writefln, writeln;
import std.string : strip, toUpper;
import translator_engine : CombinedTranslator;
import translator_llama : LlamaServerTranslator, OpenAiLocalTranslator;
import updater : checkForUpdates;

private enum UINT TIMER_IDLE_CHECK = 1;
private enum UINT TIMER_LIVE_TICK  = 2;
private enum UINT TIMER_HUD_HIDE   = 3;
private enum wstring MAIN_WND_CLASS = "ProsvetMainWnd"w;

private struct PendingOverlay {
    int generation;
    int x, y, width, height;
    ubyte[] argb;
    bool hasBlocks;
    string warningMsg;
}

private struct AppState {
    AppConfig cfg;
    HWND hwnd;
    TrayIcon tray;
    WinRtOcrEngine winrtOcr;
    RapidOcrEngine rapidOcr;
    LlamaServerTranslator llamaBackend;
    OpenAiLocalTranslator openaiBackend;
    CombinedTranslator translator;
    TranslationOverlay overlay;
    TranslationOverlay statusHud;

    bool escRegistered;
    bool liveActive;
    RectI liveRect;
    ulong lastLiveHash;

    Mutex resultMutex;
    PendingOverlay pending;
    string downloadStatusText;
    int downloadStatusPct;
    shared int generation;
    shared bool workerBusy;
    shared bool downloadBusy;
}

private __gshared AppState g_app;

private OcrEngine activeOcr(const ref AppConfig cfg) {
    if (cfg.ocrEngine == "rapidocr" && g_app.rapidOcr !is null && g_app.rapidOcr.isAvailable()) {
        return g_app.rapidOcr;
    }
    return g_app.winrtOcr;
}

private CombinedTranslator buildTranslator(const ref AppConfig cfg,
                                           out LlamaServerTranslator llamaOut,
                                           out OpenAiLocalTranslator openaiOut) {
    llamaOut = new LlamaServerTranslator(cfg);
    openaiOut = new OpenAiLocalTranslator(cfg);

    auto mode = normalizeTranslatorEngine(cfg.translatorEngine);
    if (mode == "openai") {
        return new CombinedTranslator(openaiOut, llamaOut);
    }
    return new CombinedTranslator(llamaOut, openaiOut);
}

private RenderOptions makeRenderOptions(const ref AppConfig cfg) {
    RenderOptions opts;
    opts.fontName = cfg.fontName;
    opts.minFontSize = cfg.minFontSize;
    opts.maxFontSize = cfg.maxFontSize;
    opts.overlayOpacity = cfg.overlayOpacity;
    opts.padPx = cfg.padPx;
    opts.blurComplexBg = cfg.blurComplexBg;
    return opts;
}

private string langPairLabel(const ref AppConfig cfg) {
    return cfg.sourceLang.strip().toUpper() ~ " → " ~ cfg.targetLang.strip().toUpper();
}

private void showTransientWarning(string msg, UINT durationMs = 4500) {
    KillTimer(g_app.hwnd, TIMER_HUD_HIDE);
    g_app.statusHud.presentBottomHud(msg, true);
    SetTimer(g_app.hwnd, TIMER_HUD_HIDE, durationMs, null);
}

private string effectiveOcrLang(const ref AppConfig cfg) {
    import std.string : toLower;
    auto src = cfg.sourceLang.strip().toLower();
    if (src.length > 0 && src != "auto") return cfg.sourceLang;
    // In "auto" mode, never pick the target language (e.g. Russian OCR on English Discord text!)
    auto dst = cfg.targetLang.strip().toLower();
    if (dst == "ru" || dst == "uk") return "en";
    if (dst == "en") return "ru";
    return "en";
}

private TextBlock[] runPipeline(const ref CapturedImage img, OcrEngine ocr, CombinedTranslator translator,
                                const ref AppConfig cfg, bool ocrOnly, out bool translationFailed) {
    translationFailed = false;
    if (!img.valid() || ocr is null) return null;

    auto lines = ocr.recognize(img, effectiveOcrLang(cfg));
    if (lines.length == 0) return null;

    auto blocks = groupOcrLines(lines);
    if (blocks.length == 0) return null;

    if (ocrOnly || translator is null) {
        foreach (ref b; blocks) b.translated = b.text;
        return blocks;
    }

    import translator_engine : isTranslatableText;
    // Keep only meaningful text blocks (skip "." / timestamps / tiny icon artifacts)
    TextBlock[] filtered;
    foreach (b; blocks) {
        if (isTranslatableText(b.text)) filtered ~= b;
    }
    if (filtered.length == 0) return null;

    auto srcTexts = new string[filtered.length];
    foreach (i, ref b; filtered) srcTexts[i] = b.text;

    auto translated = translator.translateBatch(srcTexts, cfg.sourceLang, cfg.targetLang);
    size_t okCount = 0;
    foreach (i, ref b; filtered) {
        if (i < translated.length && translated[i].length > 0) {
            b.translated = translated[i];
            okCount++;
        }
    }
    if (okCount == 0) {
        translationFailed = true;
        return null;
    }
    return filtered;
}

private void setEscHotkey(bool enable) {
    if (g_app.hwnd is null) return;
    if (enable && !g_app.escRegistered) {
        g_app.escRegistered = RegisterHotKey(g_app.hwnd, HK_CLEAR, 0, VK_ESCAPE) != 0;
    } else if (!enable && g_app.escRegistered) {
        UnregisterHotKey(g_app.hwnd, HK_CLEAR);
        g_app.escRegistered = false;
    }
}

private void clearOverlayAndLive() {
    atomicOp!"+="(g_app.generation, 1);
    setAutoDismissHooks(g_app.hwnd, false);
    if (g_app.liveActive) {
        KillTimer(g_app.hwnd, TIMER_LIVE_TICK);
        g_app.liveActive = false;
        g_app.lastLiveHash = 0;
    }
    g_app.statusHud.hide();
    g_app.overlay.hide();
    setEscHotkey(false);
}

/// Launches OCR + local translation on a background thread so Win32 UI & tray never freeze.
private void startAsyncTranslation(CapturedImage img, bool showHud) {
    if (!img.valid()) return;
    if (atomicLoad(g_app.workerBusy)) return;

    auto cfgSnap = g_app.cfg;
    string pair = langPairLabel(cfgSnap);

    // Fail fast with clear bottom-center HUD if llama.cpp / GGUF model isn't downloaded yet
    if (normalizeTranslatorEngine(cfgSnap.translatorEngine) == "llama" && !hasAllAssets(cfgSnap)) {
        showTransientWarning(APP_NAME ~ " (" ~ pair ~ "): " ~
            tr("Model not downloaded! Tray → Download", "Модель не скачана! ПКМ в трее → Скачать модель"));
        return;
    }

    atomicStore(g_app.workerBusy, true);
    int myGen = atomicOp!"+="(g_app.generation, 1);

    if (showHud) {
        KillTimer(g_app.hwnd, TIMER_HUD_HIDE);
        g_app.statusHud.presentBottomHud(
            APP_NAME ~ ": " ~ pair ~ " • " ~ tr("Translating...", "Перевожу..."), false);
        setEscHotkey(true);
    }

    auto ocr = activeOcr(cfgSnap);
    auto trans = g_app.translator;
    HWND targetHwnd = g_app.hwnd;

    auto t = new Thread({
        scope (exit) atomicStore(g_app.workerBusy, false);

        bool trFailed = false;
        auto blocks = runPipeline(img, ocr, trans, cfgSnap, false, trFailed);
        ubyte[] argb;
        bool hasBlocks = blocks.length > 0;
        string warn;
        if (trFailed) {
            if (normalizeTranslatorEngine(cfgSnap.translatorEngine) != "openai" && !hasAllAssets(cfgSnap)) {
                warn = APP_NAME ~ " (" ~ pair ~ "): " ~
                    tr("Neural model not downloaded! Tray → Download",
                       "Нейросеть не скачана! ПКМ в трее → Скачать модель");
            } else {
                warn = APP_NAME ~ " (" ~ pair ~ "): " ~
                    tr("Translator did not respond (check model/API)", "Переводчик не ответил (проверьте модель/API)");
            }
        } else if (hasBlocks) {
            auto opts = makeRenderOptions(cfgSnap);
            argb = renderOverlayBlocks(img, blocks, opts, true);
        }

        synchronized (g_app.resultMutex) {
            g_app.pending = PendingOverlay(myGen, img.x, img.y, img.width, img.height, argb, hasBlocks, warn);
        }
        PostMessageW(targetHwnd, WM_PROSVET_OVERLAY_DONE, cast(WPARAM) myGen, 0);
    });
    t.isDaemon = true;
    t.start();
}

private void onOverlayDone(int completedGen) {
    g_app.statusHud.hide();
    if (completedGen != atomicLoad(g_app.generation)) return;

    PendingOverlay p;
    synchronized (g_app.resultMutex) {
        p = g_app.pending;
    }
    if (p.generation != completedGen) return;

    if (p.warningMsg.length > 0) {
        showTransientWarning(p.warningMsg);
        if (!g_app.liveActive) {
            g_app.overlay.hide();
            setEscHotkey(false);
        }
        return;
    }

    if (!p.hasBlocks || p.argb.length == 0) {
        if (!g_app.liveActive) {
            g_app.overlay.hide();
            setEscHotkey(false);
        }
        return;
    }

    if (g_app.overlay.present(p.x, p.y, p.width, p.height, p.argb)) {
        setEscHotkey(true);
        // Auto-dismiss on any mouse click, wheel scroll, or key press (except in Live mode)
        setAutoDismissHooks(g_app.hwnd, !g_app.liveActive);
    }
}

private void actionTranslateSnip() {
    clearOverlayAndLive();
    auto rc = selectScreenRegion();
    if (rc.empty()) return;
    auto img = captureRect(rc.x, rc.y, rc.w, rc.h);
    startAsyncTranslation(img, true);
}

private void actionTranslateWindow() {
    clearOverlayAndLive();
    auto img = captureActiveWindow();
    startAsyncTranslation(img, true);
}

private void actionToggleLive() {
    if (g_app.liveActive) {
        clearOverlayAndLive();
        return;
    }
    clearOverlayAndLive();
    auto rc = selectScreenRegion();
    if (rc.empty()) return;

    g_app.liveRect = rc;
    g_app.liveActive = true;
    g_app.lastLiveHash = 0;

    auto img = captureRect(rc.x, rc.y, rc.w, rc.h);
    g_app.lastLiveHash = computeRegionHash(img);
    startAsyncTranslation(img, true);

    SetTimer(g_app.hwnd, TIMER_LIVE_TICK, cast(UINT) g_app.cfg.liveIntervalMs, null);
}

private void onLiveTick() {
    if (!g_app.liveActive || atomicLoad(g_app.workerBusy)) return;
    auto img = captureRect(g_app.liveRect.x, g_app.liveRect.y, g_app.liveRect.w, g_app.liveRect.h);
    if (!img.valid()) return;
    ulong h = computeRegionHash(img);
    if (h == g_app.lastLiveHash) return;
    g_app.lastLiveHash = h;
    startAsyncTranslation(img, false);
}

private void startAsyncDownload(AppConfig cfgSnap) {
    if (atomicLoad(g_app.downloadBusy)) {
        showInfoMessage(g_app.hwnd, APP_NAME,
            tr("Download is already in progress...", "Загрузка уже выполняется..."));
        return;
    }
    atomicStore(g_app.downloadBusy, true);
    KillTimer(g_app.hwnd, TIMER_HUD_HIDE);
    string startMsg = APP_NAME ~ ": " ~ tr("Starting download...", "Подготовка загрузки...");
    g_app.statusHud.presentBottomHud(startMsg, false, 0);
    updateSettingsDownloadProgress(startMsg, 0, true);

    HWND targetHwnd = g_app.hwnd;
    auto t = new Thread({
        scope (exit) atomicStore(g_app.downloadBusy, false);
        bool ok = false;
        try {
            ok = ensureAssets(cfgSnap, true, (string statusText, int pct) {
                synchronized (g_app.resultMutex) {
                    g_app.downloadStatusText = APP_NAME ~ ": " ~ statusText;
                    g_app.downloadStatusPct = pct;
                }
                PostMessageW(targetHwnd, WM_PROSVET_DOWNLOAD_PROGRESS, 0, 0);
            });
        } catch (Throwable) {
            ok = false;
        }
        PostMessageW(targetHwnd, WM_PROSVET_DOWNLOAD_DONE, ok ? 1 : 0, 0);
    });
    t.isDaemon = true;
    t.start();
}

private void applyNewConfig(AppConfig newCfg) {
    unregisterHotkeys(g_app.hwnd);
    g_app.cfg = newCfg;
    setUiLanguage(g_app.cfg.uiLanguage);
    saveConfig(g_app.cfg);

    if (g_app.translator !is null) g_app.translator.unload();
    g_app.translator = buildTranslator(g_app.cfg, g_app.llamaBackend, g_app.openaiBackend);

    registerHotkeys(g_app.hwnd, g_app.cfg);
    g_app.tray.updateTooltip(APP_NAME ~ " — " ~ tr("Local Screen Translator", "Локальный переводчик экрана"));
}

private void actionCheckUpdates() {
    auto info = checkForUpdates();
    if (!info.checked) {
        showInfoMessage(g_app.hwnd, APP_NAME,
            tr("Could not check GitHub releases right now.", "Не удалось проверить обновления на GitHub."));
        return;
    }
    if (info.hasUpdate) {
        showInfoMessage(g_app.hwnd, APP_NAME,
            tr("New version available: ", "Доступна новая версия: ") ~ info.latestVersion ~ "\n" ~ info.htmlUrl);
        if (info.htmlUrl.length > 0) openFolderInExplorer(info.htmlUrl);
    } else {
        showInfoMessage(g_app.hwnd, APP_NAME,
            tr("You are using the latest version: ", "Установлена актуальная версия: ") ~ APP_VERSION);
    }
}

private void registerHotkeys(HWND hwnd, const ref AppConfig cfg) {
    UINT m, vk;
    if (parseHotkey(cfg.hotkeySnip, m, vk)) RegisterHotKey(hwnd, HK_SNIP, m, vk);
    if (parseHotkey(cfg.hotkeyWindow, m, vk)) RegisterHotKey(hwnd, HK_WINDOW, m, vk);
    if (parseHotkey(cfg.hotkeyLive, m, vk)) RegisterHotKey(hwnd, HK_LIVE, m, vk);
}

private void unregisterHotkeys(HWND hwnd) {
    UnregisterHotKey(hwnd, HK_SNIP);
    UnregisterHotKey(hwnd, HK_WINDOW);
    UnregisterHotKey(hwnd, HK_LIVE);
    setEscHotkey(false);
}

private extern (Windows) LRESULT mainWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow {
    try {
        switch (msg) {
            case WM_HOTKEY:
                if (wp == HK_SNIP) actionTranslateSnip();
                else if (wp == HK_WINDOW) actionTranslateWindow();
                else if (wp == HK_LIVE) actionToggleLive();
                else if (wp == HK_CLEAR) clearOverlayAndLive();
                return 0;

            case WM_PROSVET_DISMISS:
                if (!g_app.liveActive) {
                    clearOverlayAndLive();
                }
                return 0;

            case WM_PROSVET_OVERLAY_DONE:
                onOverlayDone(cast(int) wp);
                return 0;

            case WM_PROSVET_DOWNLOAD_PROGRESS: {
                string statusMsg;
                int pct = -1;
                synchronized (g_app.resultMutex) {
                    statusMsg = g_app.downloadStatusText;
                    pct = g_app.downloadStatusPct;
                }
                if (statusMsg.length > 0 && atomicLoad(g_app.downloadBusy)) {
                    g_app.statusHud.presentBottomHud(statusMsg, false, pct);
                    updateSettingsDownloadProgress(statusMsg, pct, true);
                }
                return 0;
            }

            case WM_PROSVET_DOWNLOAD_DONE: {
                g_app.statusHud.hide();
                bool ok = wp != 0;
                updateSettingsDownloadProgress(
                    ok ? tr("Done! Model and llama.cpp are ready.", "Готово! Модель и llama.cpp установлены.")
                       : tr("Download failed.", "Ошибка скачивания."),
                    ok ? 100 : 0, false);
                showInfoMessage(hwnd, APP_NAME,
                    ok ? tr("Model and llama.cpp runtime are ready!", "Модель и llama.cpp успешно скачаны и готовы к работе!")
                       : tr("Download failed. Check internet connection or run --setup from terminal.",
                            "Ошибка скачивания. Проверьте интернет или запустите --setup из терминала."));
                return 0;
            }

            case WM_TIMER:
                if (wp == TIMER_IDLE_CHECK && g_app.translator !is null) {
                    g_app.translator.maybeUnloadIdle(g_app.cfg.unloadTimeoutMin);
                } else if (wp == TIMER_LIVE_TICK) {
                    onLiveTick();
                } else if (wp == TIMER_HUD_HIDE) {
                    KillTimer(hwnd, TIMER_HUD_HIDE);
                    g_app.statusHud.hide();
                }
                return 0;

            case WM_TRAYICON:
                if (lp == WM_RBUTTONUP || lp == WM_CONTEXTMENU) {
                    showTrayMenu(hwnd, g_app.liveActive, g_app.overlay.isVisible(),
                        g_app.cfg.hotkeySnip, g_app.cfg.hotkeyWindow, g_app.cfg.hotkeyLive);
                } else if (lp == WM_LBUTTONDBLCLK) {
                    openSettingsWindow(hwnd, g_app.cfg,
                        (AppConfig c) { applyNewConfig(c); },
                        (AppConfig c) { startAsyncDownload(c); });
                }
                return 0;

            case WM_COMMAND:
                switch (wp & 0xFFFF) {
                    case IDM_SNIP:
                        actionTranslateSnip();
                        break;
                    case IDM_WINDOW:
                        actionTranslateWindow();
                        break;
                    case IDM_LIVE:
                        actionToggleLive();
                        break;
                    case IDM_CLEAR:
                        clearOverlayAndLive();
                        break;
                    case IDM_SETTINGS:
                        openSettingsWindow(hwnd, g_app.cfg,
                            (AppConfig c) { applyNewConfig(c); },
                            (AppConfig c) { startAsyncDownload(c); });
                        break;
                    case IDM_DOWNLOAD:
                        startAsyncDownload(g_app.cfg);
                        break;
                    case IDM_OPEN_DIR:
                        openFolderInExplorer(getDataDir());
                        break;
                    case IDM_UPDATE:
                        actionCheckUpdates();
                        break;
                    case IDM_EXIT:
                        DestroyWindow(hwnd);
                        break;
                    default:
                        break;
                }
                return 0;

            case WM_DESTROY:
                clearOverlayAndLive();
                KillTimer(hwnd, TIMER_IDLE_CHECK);
                unregisterHotkeys(hwnd);
                g_app.tray.remove();
                g_app.statusHud.destroy();
                g_app.overlay.destroy();
                if (g_app.translator !is null) g_app.translator.unload();
                shutdownGdiplus();
                PostQuitMessage(0);
                return 0;

            default:
                break;
        }
    } catch (Throwable) {
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

// ============================================================================
// CLI commands (--check, --setup, --image=<path>)
// ============================================================================

private int runCheck(const ref AppConfig cfg) {
    auto winrt = new WinRtOcrEngine();
    auto rapid = new RapidOcrEngine();
    LlamaServerTranslator llama;
    OpenAiLocalTranslator openai;
    auto trans = buildTranslator(cfg, llama, openai);

    writefln("%s v%s", APP_NAME, APP_VERSION);
    writefln("Data dir:    %s", getDataDir());
    writefln("Config:      %s", configFilePath());
    writefln("OCR WinRT:   available=%s, langs=%s", winrt.isAvailable(), winrt.availableLanguages());
    writefln("OCR Rapid:   available=%s", rapid.isAvailable());
    writefln("Translator:  %s (assetsReady=%s)", trans.activeName(), hasAllAssets(cfg));
    writefln("Languages:   %s -> %s", cfg.sourceLang, cfg.targetLang);
    writefln("Hotkeys:     snip=%s, window=%s, live=%s", cfg.hotkeySnip, cfg.hotkeyWindow, cfg.hotkeyLive);
    stdout.flush();
    return winrt.isAvailable() ? 0 : 1;
}

private int runImageCli(const ref AppConfig cfg, string imgPath, string outPath, bool ocrOnly) {
    auto img = loadImageFile(imgPath);
    if (!img.valid()) {
        writefln("Failed to load image: %s", imgPath);
        return 1;
    }

    auto winrt = new WinRtOcrEngine();
    auto rapid = new RapidOcrEngine();
    OcrEngine ocr = (cfg.ocrEngine == "rapidocr" && rapid.isAvailable())
        ? cast(OcrEngine) rapid
        : cast(OcrEngine) winrt;

    LlamaServerTranslator llama;
    OpenAiLocalTranslator openai;
    auto trans = buildTranslator(cfg, llama, openai);
    scope (exit) {
        trans.unload();
        shutdownGdiplus();
    }

    bool trFailed = false;
    auto blocks = runPipeline(img, ocr, trans, cfg, ocrOnly, trFailed);
    writefln("Detected %s text block(s) in %sx%s image (%s):", blocks.length, img.width, img.height, ocr.name());
    foreach (i, ref b; blocks) {
        writefln("  [%s] (%s,%s %sx%s) \"%s\" -> \"%s\"",
            i + 1, b.rect.x, b.rect.y, b.rect.w, b.rect.h, b.text, b.translated);
    }

    auto opts = makeRenderOptions(cfg);
    auto rendered = renderOverlayBlocks(img, blocks, opts, false);
    CapturedImage outImg = img;
    outImg.bgra = rendered;

    string dst = outPath.length > 0 ? outPath : (stripExtension(imgPath) ~ ".prosvet.png");
    if (!saveImagePng(dst, outImg)) {
        writefln("Failed to save output PNG: %s", dst);
        return 1;
    }
    writefln("Saved rendered result: %s", dst);
    stdout.flush();
    return 0;
}

int main(string[] args) {
    enablePerMonitorDpiAwareness();

    auto cfg = loadConfig();
    setUiLanguage(cfg.uiLanguage);

    bool doCheck = false;
    bool doSetup = false;
    bool ocrOnly = false;
    string imagePath;
    string outPath;

    foreach (arg; args[1 .. $]) {
        if (arg == "--check") doCheck = true;
        else if (arg == "--setup") doSetup = true;
        else if (arg == "--ocr-only") ocrOnly = true;
        else if (arg.startsWith("--image=")) imagePath = arg[8 .. $].strip();
        else if (arg.startsWith("--out=")) outPath = arg[6 .. $].strip();
    }

    if (doCheck) return runCheck(cfg);
    if (doSetup) return ensureAssets(cfg, true) ? 0 : 1;
    if (imagePath.length > 0) return runImageCli(cfg, imagePath, outPath, ocrOnly);

    // Prevent duplicate tray instances
    HANDLE singleMutex = CreateMutexW(null, 0, "Local\\ProsvetSingleInstanceMutex"w.ptr);
    if (singleMutex !is null && GetLastError() == ERROR_ALREADY_EXISTS) {
        CloseHandle(singleMutex);
        return 0;
    }
    scope (exit) if (singleMutex !is null) CloseHandle(singleMutex);

    saveConfig(cfg);

    g_app.cfg = cfg;
    g_app.winrtOcr = new WinRtOcrEngine();
    g_app.rapidOcr = new RapidOcrEngine();
    g_app.translator = buildTranslator(cfg, g_app.llamaBackend, g_app.openaiBackend);
    g_app.overlay = new TranslationOverlay();
    g_app.statusHud = new TranslationOverlay();
    g_app.resultMutex = new Mutex();

    HINSTANCE hInst = GetModuleHandleW(null);
    WNDCLASSEXW wc;
    wc.cbSize = WNDCLASSEXW.sizeof;
    wc.lpfnWndProc = &mainWndProc;
    wc.hInstance = hInst;
    wc.lpszClassName = MAIN_WND_CLASS.ptr;
    RegisterClassExW(&wc);

    g_app.hwnd = CreateWindowExW(
        0, MAIN_WND_CLASS.ptr, "Prosvet"w.ptr, 0,
        0, 0, 0, 0,
        null, null, hInst, null
    );
    if (g_app.hwnd is null) return 1;

    g_app.tray.add(g_app.hwnd, APP_NAME ~ " — " ~ tr("Local Screen Translator", "Локальный переводчик экрана"));
    registerHotkeys(g_app.hwnd, cfg);
    SetTimer(g_app.hwnd, TIMER_IDLE_CHECK, 30_000, null);

    // Notify on launch if local neural model is not downloaded yet
    if (normalizeTranslatorEngine(cfg.translatorEngine) != "openai" && !hasAllAssets(cfg)) {
        showTransientWarning(
            APP_NAME ~ ": " ~ tr("Neural model not downloaded! Right-click tray → Download",
                                 "Нейросеть не скачана! ПКМ в трее → Скачать модель"),
            6000);
    }

    MSG msg;
    while (GetMessageW(&msg, null, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
