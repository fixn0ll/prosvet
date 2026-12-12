module translator_llama;

import config : AppConfig, resolvePath;
import core.sys.windows.winbase : CloseHandle, CREATE_NO_WINDOW, CreateProcessW, PROCESS_INFORMATION,
    Sleep, STARTUPINFOW, TerminateProcess;
import core.sys.windows.windef : DWORD, HANDLE;
import http_client : httpGet, httpPostJson;
import std.conv : to;
import std.file : exists;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : strip;
import std.utf : toUTF16;
import translator_engine : buildSingleSegmentPrompt, isTranslatableText, TranslatorEngine;

private string extractChatContent(string jsonResponse) {
    try {
        auto root = parseJSON(jsonResponse);
        if ("choices" in root && root["choices"].type == JSONType.array && root["choices"].array.length > 0) {
            auto choice = root["choices"].array[0];
            if ("message" in choice && "content" in choice["message"] &&
                choice["message"]["content"].type == JSONType.string) {
                return choice["message"]["content"].str.strip();
            }
        }
    } catch (Exception) {
    }
    return "";
}

private string buildChatRequestJson(string model, string userPrompt) {
    JSONValue usrMsg = JSONValue.emptyObject;
    usrMsg["role"] = "user";
    usrMsg["content"] = userPrompt;

    JSONValue req = JSONValue.emptyObject;
    if (model.length > 0) req["model"] = model;
    req["messages"] = JSONValue([usrMsg]);
    req["temperature"] = 0.1;
    req["top_p"] = 0.8;
    req["max_tokens"] = 512;
    req["stream"] = false;
    return req.toString();
}

/// Local managed llama.cpp server (`llama-server.exe`) with Vulkan GPU / CPU support.
/// Uses HTTP localhost API to stay 100% ABI-independent across llama.cpp releases and GGUF chat templates.
class LlamaServerTranslator : TranslatorEngine {
    private AppConfig cfg;
    private HANDLE procHandle = null;
    private bool started = false;

    this(const ref AppConfig cfg) {
        this.cfg = cfg;
    }

    void updateConfig(const ref AppConfig newCfg) {
        bool needRestart = (newCfg.modelPath != cfg.modelPath ||
                            newCfg.llamaServerExe != cfg.llamaServerExe ||
                            newCfg.useGpu != cfg.useGpu ||
                            newCfg.llamaPort != cfg.llamaPort);
        cfg = newCfg;
        if (needRestart) unload();
    }

    override string name() {
        return "llama.cpp (local GGUF)";
    }

    override bool isReady() {
        auto exe = resolvePath(cfg.llamaServerExe);
        auto mdl = resolvePath(cfg.modelPath);
        return exists(exe) && exists(mdl);
    }

    private string baseUrl() const {
        return "http://127.0.0.1:" ~ to!string(cfg.llamaPort);
    }

    private bool ensureRunning() {
        if (started) {
            auto h = httpGet(baseUrl() ~ "/health", 1000);
            if (h.ok()) return true;
            unload();
        }

        if (!isReady()) return false;

        auto exe = resolvePath(cfg.llamaServerExe);
        auto mdl = resolvePath(cfg.modelPath);
        int ngl = cfg.useGpu ? cfg.gpuLayers : 0;

        string cmdLine = "\"" ~ exe ~ "\""
            ~ " -m \"" ~ mdl ~ "\""
            ~ " --host 127.0.0.1"
            ~ " --port " ~ to!string(cfg.llamaPort)
            ~ " -c " ~ to!string(cfg.ctxSize)
            ~ " -t " ~ to!string(cfg.threads)
            ~ " -ngl " ~ to!string(ngl)
            ~ " --log-disable";

        auto wCmd = toUTF16(cmdLine ~ "\0").dup;
        STARTUPINFOW si;
        si.cb = STARTUPINFOW.sizeof;
        PROCESS_INFORMATION pi;

        if (!CreateProcessW(null, wCmd.ptr, null, null, 0, CREATE_NO_WINDOW, null, null, &si, &pi)) {
            return false;
        }
        CloseHandle(pi.hThread);
        procHandle = pi.hProcess;
        started = true;

        // Wait up to 25 seconds for model load
        for (int i = 0; i < 125; ++i) {
            Sleep(200);
            auto h = httpGet(baseUrl() ~ "/health", 1000);
            if (h.ok()) return true;
        }
        return false;
    }

    override string[] translateBatch(const(string)[] texts, string srcLang, string dstLang) {
        auto results = new string[texts.length];
        if (texts.length == 0 || !ensureRunning()) return results;

        foreach (i, t; texts) {
            if (!isTranslatableText(t)) continue;
            string userPrompt = buildSingleSegmentPrompt(t, srcLang, dstLang);
            string body = buildChatRequestJson("local", userPrompt);

            auto resp = httpPostJson(baseUrl() ~ "/v1/chat/completions", body, "", 25000);
            if (!resp.ok()) continue;

            auto content = extractChatContent(resp.body);
            if (content.length > 0) results[i] = content;
        }
        return results;
    }

    override void unload() {
        if (procHandle !is null) {
            TerminateProcess(procHandle, 0);
            CloseHandle(procHandle);
            procHandle = null;
        }
        started = false;
    }
}

/// Secondary / external local OpenAI-compatible backend (Ollama, LM Studio, external llama-server, or CTranslate2 bridge).
class OpenAiLocalTranslator : TranslatorEngine {
    private AppConfig cfg;

    this(const ref AppConfig cfg) {
        this.cfg = cfg;
    }

    void updateConfig(const ref AppConfig newCfg) {
        cfg = newCfg;
    }

    override string name() {
        return "Local OpenAI API (" ~ cfg.localApiModel ~ ")";
    }

    override bool isReady() {
        return cfg.localApiUrl.length > 0;
    }

    override string[] translateBatch(const(string)[] texts, string srcLang, string dstLang) {
        auto results = new string[texts.length];
        if (texts.length == 0 || !isReady()) return results;

        foreach (i, t; texts) {
            if (!isTranslatableText(t)) continue;
            string userPrompt = buildSingleSegmentPrompt(t, srcLang, dstLang);
            string body = buildChatRequestJson(cfg.localApiModel, userPrompt);

            auto resp = httpPostJson(cfg.localApiUrl, body, cfg.localApiKey, 25000);
            if (!resp.ok()) continue;

            auto content = extractChatContent(resp.body);
            if (content.length > 0) results[i] = content;
        }
        return results;
    }

    override void unload() {
        // Managed externally
    }
}
