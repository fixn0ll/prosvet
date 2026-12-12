module config;

import i18n : normalizeUiLanguage;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, thisExePath, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildNormalizedPath, buildPath, dirName, isAbsolute;
import std.process : environment;
import std.string : strip, toLower;

enum string APP_NAME = "Prosvet";
enum string APP_VERSION = "0.1.0";

struct ModelPreset {
    string id;
    string labelEn;
    string labelRu;
    string engine;     // "llama" | "openai"
    string modelFile;  // relative to dataDir
    string downloadUrl;
}

static immutable ModelPreset[] builtinPresets = [
    ModelPreset(
        "llama:hy-mt1.5-1.8b",
        "HY-MT1.5 1.8B (Q4_K_M, ~1.1 GB — dedicated translator, fast)",
        "HY-MT1.5 1.8B (Q4_K_M, ~1.1 ГБ — спецмодель для перевода, быстрая)",
        "llama",
        "models/HY-MT1.5-1.8B-Q4_K_M.gguf",
        "https://huggingface.co/tencent/HY-MT1.5-1.8B-GGUF/resolve/main/HY-MT1.5-1.8B-Q4_K_M.gguf"
    ),
    ModelPreset(
        "llama:translategemma-4b",
        "TranslateGemma 4B (Q4_K_M, ~2.5 GB — Google dedicated translator)",
        "TranslateGemma 4B (Q4_K_M, ~2.5 ГБ — спецмодель Google, лучшее качество)",
        "llama",
        "models/translategemma-4b-it.Q4_K_M.gguf",
        "https://huggingface.co/mradermacher/translategemma-4b-it-GGUF/resolve/main/translategemma-4b-it.Q4_K_M.gguf"
    ),
    ModelPreset(
        "llama:qwen2.5-3b",
        "Qwen2.5 3B Instruct (Q4_K_M, ~2.0 GB — general LLM)",
        "Qwen2.5 3B Instruct (Q4_K_M, ~2.0 ГБ — универсальная LLM)",
        "llama",
        "models/qwen2.5-3b-instruct-q4_k_m.gguf",
        "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf"
    ),
    ModelPreset(
        "openai:local",
        "External local server (Ollama / LM Studio / llama-server)",
        "Внешний локальный сервер (Ollama / LM Studio / llama-server)",
        "openai",
        "",
        ""
    ),
];

struct AppConfig {
    // OCR
    string ocrEngine = "winrt";      // "winrt" (built-in Windows OCR)
    string sourceLang = "en";        // BCP-47 tag: "en", "ja", "zh-Hans", "de", "fr", "auto"
    string targetLang = "ru";        // target language code: "ru", "en", ...

    // Combined local translator
    string translatorEngine = "llama"; // "llama" | "openai" | "hybrid"
    string modelPreset = "llama:hy-mt1.5-1.8b";
    string llamaServerExe = "runtime/llama-server.exe";
    string modelPath = "models/HY-MT1.5-1.8B-Q4_K_M.gguf";
    int llamaPort = 18432;
    bool useGpu = true;
    int gpuLayers = 99;
    int threads = 4;
    int ctxSize = 2048;
    int unloadTimeoutMin = 5;

    // Secondary / External OpenAI-compatible local endpoint (Ollama, LM Studio, CTranslate2 bridge)
    string localApiUrl = "http://127.0.0.1:11434/v1/chat/completions";
    string localApiModel = "qwen2.5:1.5b";
    string localApiKey = "";

    // Hotkeys
    string hotkeySnip = "Alt+Q";
    string hotkeyWindow = "Alt+W";
    string hotkeyLive = "Alt+L";

    // Overlay & Inpainting
    string fontName = "Segoe UI";
    int minFontSize = 10;
    int maxFontSize = 36;
    int overlayOpacity = 250; // 0..255
    int padPx = 3;
    bool blurComplexBg = true;
    int liveIntervalMs = 450;

    // App
    string uiLanguage = "ru";
    bool startMinimized = false;
    bool autoDownload = true;
}

private __gshared string g_dataDir;

string getExeDir() {
    return dirName(thisExePath());
}

bool isDirWritable(string dir) {
    import std.file : remove;
    try {
        mkdirRecurse(dir);
        auto probe = buildPath(dir, ".prosvet_write_test");
        write(probe, "ok");
        remove(probe);
        return true;
    } catch (Exception) {
        return false;
    }
}

string getDataDir() {
    if (g_dataDir.length > 0) return g_dataDir;

    auto exeDir = getExeDir();
    // Portable mode if config.json, portable marker, or models/ exists next to exe
    bool preferPortable = exists(buildPath(exeDir, "config.json")) ||
                          exists(buildPath(exeDir, "portable")) ||
                          exists(buildPath(exeDir, "runtime")) ||
                          exists(buildPath(exeDir, "models"));
    if (preferPortable && isDirWritable(exeDir)) {
        g_dataDir = exeDir;
        return g_dataDir;
    }

    auto localApp = environment.get("LOCALAPPDATA", "");
    if (localApp.length > 0) {
        auto appDir = buildPath(localApp, APP_NAME);
        if (isDirWritable(appDir)) {
            g_dataDir = appDir;
            return g_dataDir;
        }
    }

    g_dataDir = exeDir;
    return g_dataDir;
}

string resolvePath(string p) {
    if (p.length == 0) return "";
    if (isAbsolute(p)) return buildNormalizedPath(p);
    return buildNormalizedPath(buildPath(getDataDir(), p));
}

string configFilePath() {
    return buildPath(getDataDir(), "config.json");
}

string normalizeTranslatorEngine(string e) {
    auto s = e.strip().toLower();
    if (s == "openai" || s == "ollama" || s == "external") return "openai";
    if (s == "hybrid" || s == "auto") return "hybrid";
    return "llama";
}

const(ModelPreset)* findPreset(string id) {
    foreach (ref p; builtinPresets) {
        if (p.id == id) return &p;
    }
    return null;
}

void applyPreset(ref AppConfig cfg, string presetId) {
    auto p = findPreset(presetId);
    if (p is null) return;
    cfg.modelPreset = p.id;
    cfg.translatorEngine = p.engine;
    if (p.modelFile.length > 0) {
        cfg.modelPath = p.modelFile;
    }
}

private string jStr(const ref JSONValue root, string key, string fallback) {
    if (key in root && root[key].type == JSONType.string) return root[key].str;
    return fallback;
}

private int jInt(const ref JSONValue root, string key, int fallback) {
    if (key in root) {
        if (root[key].type == JSONType.integer) return cast(int) root[key].integer;
        if (root[key].type == JSONType.uinteger) return cast(int) root[key].uinteger;
    }
    return fallback;
}

private bool jBool(const ref JSONValue root, string key, bool fallback) {
    if (key in root) {
        if (root[key].type == JSONType.true_) return true;
        if (root[key].type == JSONType.false_) return false;
    }
    return fallback;
}

AppConfig loadConfig() {
    AppConfig cfg;
    auto path = configFilePath();
    if (!exists(path)) return cfg;

    try {
        auto root = parseJSON(readText(path));
        if (root.type != JSONType.object) return cfg;

        cfg.ocrEngine = jStr(root, "ocrEngine", cfg.ocrEngine);
        cfg.sourceLang = jStr(root, "sourceLang", cfg.sourceLang);
        cfg.targetLang = jStr(root, "targetLang", cfg.targetLang);

        cfg.translatorEngine = normalizeTranslatorEngine(jStr(root, "translatorEngine", cfg.translatorEngine));
        cfg.modelPreset = jStr(root, "modelPreset", cfg.modelPreset);
        cfg.llamaServerExe = jStr(root, "llamaServerExe", cfg.llamaServerExe);
        cfg.modelPath = jStr(root, "modelPath", cfg.modelPath);
        cfg.llamaPort = jInt(root, "llamaPort", cfg.llamaPort);
        cfg.useGpu = jBool(root, "useGpu", cfg.useGpu);
        cfg.gpuLayers = jInt(root, "gpuLayers", cfg.gpuLayers);
        cfg.threads = jInt(root, "threads", cfg.threads);
        cfg.ctxSize = jInt(root, "ctxSize", cfg.ctxSize);
        cfg.unloadTimeoutMin = jInt(root, "unloadTimeoutMin", cfg.unloadTimeoutMin);

        cfg.localApiUrl = jStr(root, "localApiUrl", cfg.localApiUrl);
        cfg.localApiModel = jStr(root, "localApiModel", cfg.localApiModel);
        cfg.localApiKey = jStr(root, "localApiKey", cfg.localApiKey);

        cfg.hotkeySnip = jStr(root, "hotkeySnip", cfg.hotkeySnip);
        cfg.hotkeyWindow = jStr(root, "hotkeyWindow", cfg.hotkeyWindow);
        cfg.hotkeyLive = jStr(root, "hotkeyLive", cfg.hotkeyLive);

        cfg.fontName = jStr(root, "fontName", cfg.fontName);
        cfg.minFontSize = jInt(root, "minFontSize", cfg.minFontSize);
        cfg.maxFontSize = jInt(root, "maxFontSize", cfg.maxFontSize);
        cfg.overlayOpacity = jInt(root, "overlayOpacity", cfg.overlayOpacity);
        cfg.padPx = jInt(root, "padPx", cfg.padPx);
        cfg.blurComplexBg = jBool(root, "blurComplexBg", cfg.blurComplexBg);
        cfg.liveIntervalMs = jInt(root, "liveIntervalMs", cfg.liveIntervalMs);

        cfg.uiLanguage = normalizeUiLanguage(jStr(root, "uiLanguage", cfg.uiLanguage));
        cfg.startMinimized = jBool(root, "startMinimized", cfg.startMinimized);
        cfg.autoDownload = jBool(root, "autoDownload", cfg.autoDownload);
    } catch (Exception) {
        // Fallback to defaults on corrupted config
    }
    return cfg;
}

void saveConfig(const ref AppConfig cfg) {
    mkdirRecurse(getDataDir());
    JSONValue root = JSONValue.emptyObject;

    root["ocrEngine"] = cfg.ocrEngine;
    root["sourceLang"] = cfg.sourceLang;
    root["targetLang"] = cfg.targetLang;

    root["translatorEngine"] = cfg.translatorEngine;
    root["modelPreset"] = cfg.modelPreset;
    root["llamaServerExe"] = cfg.llamaServerExe;
    root["modelPath"] = cfg.modelPath;
    root["llamaPort"] = cfg.llamaPort;
    root["useGpu"] = cfg.useGpu;
    root["gpuLayers"] = cfg.gpuLayers;
    root["threads"] = cfg.threads;
    root["ctxSize"] = cfg.ctxSize;
    root["unloadTimeoutMin"] = cfg.unloadTimeoutMin;

    root["localApiUrl"] = cfg.localApiUrl;
    root["localApiModel"] = cfg.localApiModel;
    root["localApiKey"] = cfg.localApiKey;

    root["hotkeySnip"] = cfg.hotkeySnip;
    root["hotkeyWindow"] = cfg.hotkeyWindow;
    root["hotkeyLive"] = cfg.hotkeyLive;

    root["fontName"] = cfg.fontName;
    root["minFontSize"] = cfg.minFontSize;
    root["maxFontSize"] = cfg.maxFontSize;
    root["overlayOpacity"] = cfg.overlayOpacity;
    root["padPx"] = cfg.padPx;
    root["blurComplexBg"] = cfg.blurComplexBg;
    root["liveIntervalMs"] = cfg.liveIntervalMs;

    root["uiLanguage"] = cfg.uiLanguage;
    root["startMinimized"] = cfg.startMinimized;
    root["autoDownload"] = cfg.autoDownload;

    write(configFilePath(), root.toPrettyString());
}

unittest {
    AppConfig c;
    assert(normalizeTranslatorEngine("LLAMA") == "llama");
    assert(normalizeTranslatorEngine("ollama") == "openai");
    assert(normalizeTranslatorEngine("hybrid") == "hybrid");
    applyPreset(c, "llama:qwen2.5-3b");
    assert(c.modelPath == "models/qwen2.5-3b-instruct-q4_k_m.gguf");
    assert(c.translatorEngine == "llama");
}
