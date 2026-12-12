module ocr_rapid;

import capture : CapturedImage, saveImagePng;
import config : getDataDir, resolvePath;
import ocr_engine : OcrEngine, OcrLine, RectI;
import std.algorithm.comparison : max, min;
import std.file : exists, remove;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Config, execute;
import std.string : indexOf, strip;

/// RapidOCR (PaddleOCR v4 ONNX) backend via standalone `RapidOCR-json.exe`.
/// Ideal for games, stylized fonts, and manga where Windows OCR struggles.
class RapidOcrEngine : OcrEngine {
    private string exeRelPath;

    this(string exeRelPath = "runtime/RapidOCR-json/RapidOCR-json.exe") {
        this.exeRelPath = exeRelPath;
    }

    override string name() {
        return "RapidOCR (PaddleOCR ONNX)";
    }

    override bool isAvailable() {
        auto exe = resolvePath(exeRelPath);
        return exe.length > 0 && exists(exe);
    }

    override OcrLine[] recognize(const ref CapturedImage img, string langTag) {
        if (!img.valid() || !isAvailable()) return null;

        auto tmpPng = buildPath(getDataDir(), "_prosvet_ocr_tmp.png");
        if (!saveImagePng(tmpPng, img)) return null;
        scope (exit) {
            cleanupFile(tmpPng);
        }

        auto exe = resolvePath(exeRelPath);
        auto res = execute([exe, "--image_path=" ~ tmpPng], null, Config.suppressConsole, size_t.max, dirName(exe));
        if (res.status != 0 || res.output.length == 0) return null;

        return parseRapidOcrJson(res.output, img.width, img.height);
    }
}

private void cleanupFile(string p) {
    if (exists(p)) {
        try remove(p); catch (Exception) {}
    }
}

OcrLine[] parseRapidOcrJson(string output, int imgW, int imgH) {
    OcrLine[] lines;
    // RapidOCR-json may print init banners before the JSON object line
    auto braceIdx = output.indexOf('{');
    if (braceIdx < 0) return lines;

    try {
        auto root = parseJSON(output[braceIdx .. $]);
        if (!("code" in root) || root["code"].type != JSONType.integer || root["code"].integer != 100) {
            return lines;
        }
        if (!("data" in root) || root["data"].type != JSONType.array) return lines;

        foreach (item; root["data"].array) {
            if (!("text" in item) || item["text"].type != JSONType.string) continue;
            auto text = item["text"].str.strip();
            if (text.length == 0) continue;

            if (!("box" in item) || item["box"].type != JSONType.array || item["box"].array.length < 4) continue;

            int minX = int.max, minY = int.max, maxX = int.min, maxY = int.min;
            foreach (pt; item["box"].array) {
                if (pt.type != JSONType.array || pt.array.length < 2) continue;
                int px = cast(int) pt.array[0].integer;
                int py = cast(int) pt.array[1].integer;
                minX = min(minX, px);
                minY = min(minY, py);
                maxX = max(maxX, px);
                maxY = max(maxY, py);
            }

            if (maxX > minX && maxY > minY) {
                int rx = max(0, minX);
                int ry = max(0, minY);
                int rw = min(imgW - rx, maxX - rx);
                int rh = min(imgH - ry, maxY - ry);
                if (rw > 0 && rh > 0) {
                    lines ~= OcrLine(RectI(rx, ry, rw, rh), text);
                }
            }
        }
    } catch (Exception) {
    }
    return lines;
}

unittest {
    string sample = `OCR init completed.
{"code":100,"data":[{"box":[[10,20],[210,20],[210,44],[10,44]],"score":0.98,"text":"Press E to interact"}]}`;
    auto res = parseRapidOcrJson(sample, 400, 200);
    assert(res.length == 1);
    assert(res[0].text == "Press E to interact");
    assert(res[0].rect == RectI(10, 20, 200, 24));
}
