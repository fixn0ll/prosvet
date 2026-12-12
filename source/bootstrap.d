module bootstrap;

import config : AppConfig, findPreset, resolvePath;
import core.sys.windows.winbase : Sleep;
import http_client : httpGet;
import i18n : tr;
import std.algorithm.comparison : clamp;
import std.algorithm.searching : canFind, endsWith;
import std.conv : to;
import std.file : copy, dirEntries, exists, getSize, mkdirRecurse, remove, rmdirRecurse, SpanMode;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName;
import std.process : Config, execute, spawnProcess, tryWait;
import std.stdio : stdout, writefln, writeln;
import std.string : indexOf, splitLines, strip, toLower;

alias DownloadProgressCallback = void delegate(string statusText, int percent);

private enum string LlamaReleasesListApi =
    "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=8";
private enum string FallbackVulkanZipUrl =
    "https://github.com/ggml-org/llama.cpp/releases/download/b13171/llama-b13171-bin-win-vulkan-x64.zip";
private enum string FallbackCpuZipUrl =
    "https://github.com/ggml-org/llama.cpp/releases/download/b13171/llama-b13171-bin-win-cpu-x64.zip";

bool hasLlamaServer(const ref AppConfig cfg) {
    return exists(resolvePath(cfg.llamaServerExe));
}

bool hasModel(const ref AppConfig cfg) {
    return cfg.modelPath.length > 0 && exists(resolvePath(cfg.modelPath));
}

bool hasAllAssets(const ref AppConfig cfg) {
    if (cfg.translatorEngine == "openai") return true;
    return hasLlamaServer(cfg) && hasModel(cfg);
}

private void cleanupTemp(string zipPath, string extractDir) {
    if (exists(zipPath)) {
        try remove(zipPath); catch (Exception) {}
    }
    if (exists(extractDir)) {
        try rmdirRecurse(extractDir); catch (Exception) {}
    }
}

private ulong fetchContentLength(string url) {
    auto res = execute(["curl.exe", "-sIL", "--max-time", "10", url], null, Config.suppressConsole);
    if (res.status != 0) return 0;
    ulong lastLen = 0;
    foreach (line; res.output.splitLines()) {
        auto low = line.strip().toLower();
        if (low.length > 15 && low[0 .. 15] == "content-length:") {
            try {
                lastLen = to!ulong(low[15 .. $].strip());
            } catch (Exception) {}
        }
    }
    return lastLen;
}

private bool runCurlDownload(string url, string dstPath, string stageLabel, DownloadProgressCallback onProgress) {
    mkdirRecurse(dirName(dstPath));
    if (exists(dstPath)) {
        try remove(dstPath); catch (Exception) {}
    }

    ulong totalBytes = onProgress !is null ? fetchContentLength(url) : 0;
    if (onProgress !is null) {
        onProgress(stageLabel ~ " 0%", 0);
    }

    auto pid = spawnProcess(["curl.exe", "-fsSL", "--retry", "2", "-o", dstPath, url], null, Config.suppressConsole);
    int lastPct = -1;
    ulong lastMb = ulong.max;

    while (true) {
        auto st = tryWait(pid);
        if (st.terminated) {
            bool ok = st.status == 0 && exists(dstPath);
            if (ok && onProgress !is null) {
                onProgress(stageLabel ~ " 100%", 100);
            }
            return ok;
        }

        if (onProgress !is null && exists(dstPath)) {
            ulong curBytes = 0;
            try curBytes = getSize(dstPath); catch (Exception) {}
            ulong curMb = curBytes / (1024 * 1024);

            if (totalBytes > 0) {
                int pct = clamp(cast(int)(curBytes * 100 / totalBytes), 0, 99);
                ulong totMb = totalBytes / (1024 * 1024);
                if (pct != lastPct || curMb != lastMb) {
                    lastPct = pct;
                    lastMb = curMb;
                    string msg = stageLabel ~ " " ~ to!string(pct) ~ "% (" ~ to!string(curMb) ~ " / " ~ to!string(totMb) ~ " MB)";
                    onProgress(msg, pct);
                }
            } else if (curMb != lastMb) {
                lastMb = curMb;
                string msg = stageLabel ~ " (" ~ to!string(curMb) ~ " MB)";
                onProgress(msg, -1);
            }
        }
        Sleep(250);
    }
}

/// Resolves the latest Windows x64 Vulkan (or CPU fallback) zip URL from llama.cpp GitHub releases.
private string resolveLlamaZipUrl(bool preferVulkan) {
    auto res = execute([
        "curl.exe", "-fsSL", "--max-time", "12",
        "-H", "User-Agent: Prosvet/0.1",
        LlamaReleasesListApi
    ], null, Config.suppressConsole);

    if (res.status == 0 && res.output.length > 0) {
        try {
            auto root = parseJSON(res.output);
            if (root.type == JSONType.array) {
                foreach (rel; root.array) {
                    if (!("assets" in rel) || rel["assets"].type != JSONType.array) continue;
                    string vulkanUrl, cpuUrl;
                    foreach (asset; rel["assets"].array) {
                        if (!("name" in asset) || !("browser_download_url" in asset)) continue;
                        string n = asset["name"].str;
                        string u = asset["browser_download_url"].str;
                        if (!n.endsWith(".zip")) continue;
                        if (n.canFind("win-vulkan-x64")) vulkanUrl = u;
                        else if (n.canFind("win-cpu-x64")) cpuUrl = u;
                    }
                    if (preferVulkan && vulkanUrl.length > 0) return vulkanUrl;
                    if (!preferVulkan && cpuUrl.length > 0) return cpuUrl;
                    if (vulkanUrl.length > 0) return vulkanUrl;
                    if (cpuUrl.length > 0) return cpuUrl;
                }
            }
        } catch (Exception) {
        }
    }

    // Verified fallback in case GitHub API rate-limits anonymous requests
    return preferVulkan ? FallbackVulkanZipUrl : FallbackCpuZipUrl;
}

bool downloadLlamaRuntime(const ref AppConfig cfg, DownloadProgressCallback onProgress = null) {
    auto targetExe = resolvePath(cfg.llamaServerExe);
    auto runtimeDir = dirName(targetExe);
    mkdirRecurse(runtimeDir);

    if (onProgress !is null) {
        onProgress(tr("Finding latest llama.cpp...", "Поиск релиза llama.cpp..."), -1);
    } else {
        writeln(tr("Resolving latest llama.cpp Windows release...", "Поиск последнего релиза llama.cpp для Windows..."));
        stdout.flush();
    }

    auto zipUrl = resolveLlamaZipUrl(cfg.useGpu);
    if (zipUrl.length == 0) {
        if (onProgress is null) writeln(tr("Failed to query llama.cpp release URL.", "Не удалось получить ссылку на релиз llama.cpp."));
        return false;
    }

    auto zipPath = buildPath(runtimeDir, "_llama_runtime.zip");
    auto extractDir = buildPath(runtimeDir, "_llama_extract");
    scope (exit) {
        cleanupTemp(zipPath, extractDir);
    }

    if (onProgress is null) {
        writefln(tr("Downloading llama.cpp runtime: %s", "Скачивание llama.cpp: %s"), zipUrl);
        stdout.flush();
    }
    if (!runCurlDownload(zipUrl, zipPath, tr("Downloading llama.cpp:", "Скачивание llama.cpp:"), onProgress)) {
        if (onProgress is null) writeln(tr("Failed to download llama.cpp runtime.", "Ошибка скачивания llama.cpp."));
        return false;
    }

    if (onProgress !is null) {
        onProgress(tr("Extracting llama.cpp...", "Распаковка llama.cpp..."), 100);
    }
    // Extract with built-in tar.exe (Windows 10/11 supports zip natively via bsdtar)
    mkdirRecurse(extractDir);
    auto tarRes = execute(["tar.exe", "-xf", zipPath, "-C", extractDir], null, Config.suppressConsole);
    if (tarRes.status != 0) {
        if (onProgress is null) writeln(tr("Failed to extract llama.cpp archive.", "Ошибка распаковки архива llama.cpp."));
        return false;
    }

    // Copy llama-server.exe and required *.dll files into runtimeDir
    bool foundServer = false;
    foreach (entry; dirEntries(extractDir, SpanMode.depth)) {
        if (entry.isDir) continue;
        auto bn = baseName(entry.name);
        if (bn == "llama-server.exe" || bn.endsWith(".dll")) {
            copy(entry.name, buildPath(runtimeDir, bn));
            if (bn == "llama-server.exe") foundServer = true;
        }
    }
    return foundServer && exists(targetExe);
}

bool downloadSelectedModel(const ref AppConfig cfg, DownloadProgressCallback onProgress = null) {
    auto preset = findPreset(cfg.modelPreset);
    if (preset is null || preset.downloadUrl.length == 0) {
        if (onProgress is null) writeln(tr("No download URL for selected model preset.", "Для выбранного пресета нет ссылки на скачивание."));
        return false;
    }
    auto dst = resolvePath(cfg.modelPath);
    if (onProgress is null) {
        writefln(tr("Downloading model: %s", "Скачивание модели: %s"), preset.downloadUrl);
        stdout.flush();
    }
    return runCurlDownload(preset.downloadUrl, dst, tr("Downloading model:", "Скачивание модели:"), onProgress);
}

bool ensureAssets(const ref AppConfig cfg, bool allowDownload, DownloadProgressCallback onProgress = null) {
    if (cfg.translatorEngine == "openai") return true;

    bool srvOk = hasLlamaServer(cfg);
    bool mdlOk = hasModel(cfg);
    if (srvOk && mdlOk) return true;

    if (!allowDownload) {
        if (onProgress is null) {
            if (!srvOk) writefln(tr("Missing llama-server.exe: %s", "Отсутствует llama-server.exe: %s"), resolvePath(cfg.llamaServerExe));
            if (!mdlOk) writefln(tr("Missing GGUF model: %s", "Отсутствует GGUF-модель: %s"), resolvePath(cfg.modelPath));
        }
        return false;
    }

    if (!srvOk && !downloadLlamaRuntime(cfg, onProgress)) return false;
    if (!mdlOk && !downloadSelectedModel(cfg, onProgress)) return false;
    return true;
}
