module translator_engine;

import core.time : MonoTime, seconds;
import std.conv : to;
import std.string : indexOf, splitLines, strip, toLower;

interface TranslatorEngine {
    string name();
    bool isReady();
    string[] translateBatch(const(string)[] texts, string srcLang, string dstLang);
    void unload();
}

/// Bounded in-memory translation cache (eliminates redundant LLM calls in Discord & Live mode).
struct TranslationCache {
    private string[string] map;
    private enum size_t MaxEntries = 2048;

    private static string makeKey(string text, string srcLang, string dstLang) {
        return srcLang ~ "|" ~ dstLang ~ "|" ~ text;
    }

    bool lookup(string text, string srcLang, string dstLang, out string value) const {
        auto k = makeKey(text, srcLang, dstLang);
        if (auto p = k in map) {
            value = *p;
            return true;
        }
        return false;
    }

    void put(string text, string srcLang, string dstLang, string translated) {
        if (text.length == 0 || translated.length == 0) return;
        if (map.length >= MaxEntries) {
            map.clear(); // ponytail: simple clear on overflow; upgrade to LRU list if >2048 unique strings/session
        }
        map[makeKey(text, srcLang, dstLang)] = translated;
    }

    void clear() {
        map.clear();
    }
}

string languageDisplayName(string code) {
    auto c = code.strip().toLower();
    switch (c) {
        case "ru": return "Russian";
        case "en": return "English";
        case "ja": return "Japanese";
        case "zh":
        case "zh-hans":
        case "zh-hant": return "Chinese";
        case "ko": return "Korean";
        case "de": return "German";
        case "fr": return "French";
        case "es": return "Spanish";
        case "it": return "Italian";
        case "pt": return "Portuguese";
        case "uk": return "Ukrainian";
        case "pl": return "Polish";
        default: return code.length > 0 ? code : "auto-detected language";
    }
}

/// Returns true if `text` contains meaningful words worth translating (skips timestamps, ".", pure numbers).
bool isTranslatableText(string text) {
    import std.uni : isAlpha;
    auto s = text.strip();
    if (s.length < 2) return false;
    size_t alphaCount = 0;
    foreach (dchar ch; s) {
        if (isAlpha(ch)) alphaCount++;
    }
    return alphaCount >= 3;
}

/// Official clean single-segment prompt optimized for dedicated MT models (HY-MT1.5, TranslateGemma, etc.).
string buildSingleSegmentPrompt(string text, string srcLang, string dstLang) {
    string dst = languageDisplayName(dstLang);
    return "Translate the following segment into " ~ dst ~ ", without additional explanation.\n\n" ~ text;
}

/// Builds a concise, chat/UI-friendly numbered batch prompt for local LLMs.
string buildBatchPrompt(const(string)[] texts, string srcLang, string dstLang) {
    string dst = languageDisplayName(dstLang);
    string prompt = "Translate each numbered UI/chat line into natural " ~ dst ~ ". "
        ~ "Keep slang, names, numbers and tone natural. "
        ~ "Reply ONLY with the same numbered lines [1], [2], ... and nothing else.\n\n";
    foreach (i, t; texts) {
        prompt ~= "[" ~ to!string(i + 1) ~ "] " ~ t ~ "\n";
    }
    return prompt;
}

/// Parses numbered LLM output `[1] ...`, `[2] ...` back into an array matching `expectedCount`.
string[] parseNumberedResponse(string raw, size_t expectedCount) {
    auto results = new string[expectedCount];
    if (expectedCount == 0 || raw.length == 0) return results;

    if (expectedCount == 1) {
        auto cleaned = raw.strip();
        if (cleaned.length >= 3 && cleaned[0] == '[') {
            auto closeIdx = cleaned.indexOf(']');
            if (closeIdx > 0 && closeIdx <= 4) {
                cleaned = cleaned[closeIdx + 1 .. $].strip();
            }
        }
        results[0] = cleaned;
        return results;
    }

    ptrdiff_t currentIdx = -1;
    foreach (line; raw.splitLines()) {
        auto s = line.strip();
        if (s.length == 0) continue;

        bool matchedTag = false;
        if (s[0] == '[') {
            auto closeIdx = s.indexOf(']');
            if (closeIdx > 1 && closeIdx <= 5) {
                try {
                    auto num = to!size_t(s[1 .. closeIdx]);
                    if (num >= 1 && num <= expectedCount) {
                        currentIdx = cast(ptrdiff_t)(num - 1);
                        results[currentIdx] = s[closeIdx + 1 .. $].strip();
                        matchedTag = true;
                    }
                } catch (Exception) {
                }
            }
        }

        if (!matchedTag && currentIdx >= 0 && currentIdx < cast(ptrdiff_t) expectedCount) {
            if (results[currentIdx].length > 0) results[currentIdx] ~= " ";
            results[currentIdx] ~= s;
        }
    }
    return results;
}

/// Combined translator with cache, primary+fallback engines, and idle auto-unload.
class CombinedTranslator {
    TranslatorEngine primary;
    TranslatorEngine fallback;
    TranslationCache cache;
    private MonoTime lastUsed;
    private bool hasUsed;

    this(TranslatorEngine primary, TranslatorEngine fallback = null) {
        this.primary = primary;
        this.fallback = fallback;
    }

    string activeName() {
        if (primary !is null && primary.isReady()) return primary.name();
        if (fallback !is null && fallback.isReady()) return fallback.name();
        if (primary !is null) return primary.name();
        if (fallback !is null) return fallback.name();
        return "None";
    }

    string[] translateBatch(const(string)[] texts, string srcLang, string dstLang) {
        auto results = new string[texts.length];
        if (texts.length == 0) return results;

        // 1. Serve cached entries immediately
        size_t[] missIndices;
        string[] missTexts;
        foreach (i, t; texts) {
            auto trimmed = t.strip();
            if (trimmed.length == 0) continue;
            string hit;
            if (cache.lookup(trimmed, srcLang, dstLang, hit)) {
                results[i] = hit;
            } else {
                missIndices ~= i;
                missTexts ~= trimmed;
            }
        }

        if (missTexts.length == 0) return results;

        // 2. Call primary engine; if empty/unavailable, try fallback engine
        string[] translated;
        if (primary !is null && primary.isReady()) {
            translated = primary.translateBatch(missTexts, srcLang, dstLang);
        }
        bool anyValid = false;
        foreach (s; translated) {
            if (s.length > 0) { anyValid = true; break; }
        }
        if (!anyValid && fallback !is null && fallback.isReady()) {
            translated = fallback.translateBatch(missTexts, srcLang, dstLang);
        }

        lastUsed = MonoTime.currTime;
        hasUsed = true;

        // 3. Populate results & cache
        foreach (k, origIdx; missIndices) {
            if (k < translated.length && translated[k].length > 0) {
                results[origIdx] = translated[k];
                cache.put(missTexts[k], srcLang, dstLang, translated[k]);
            }
        }
        return results;
    }

    void maybeUnloadIdle(int unloadTimeoutMin) {
        if (unloadTimeoutMin <= 0 || !hasUsed) return;
        auto elapsed = MonoTime.currTime - lastUsed;
        if (elapsed >= seconds(unloadTimeoutMin * 60)) {
            unload();
            hasUsed = false;
        }
    }

    void unload() {
        if (primary !is null) primary.unload();
        if (fallback !is null) fallback.unload();
    }
}

unittest {
    auto parsed = parseNumberedResponse("[1] Привет всем!\n[2] Как дела в дискорде?", 2);
    assert(parsed.length == 2);
    assert(parsed[0] == "Привет всем!");
    assert(parsed[1] == "Как дела в дискорде?");

    auto single = parseNumberedResponse("[1] Готово", 1);
    assert(single[0] == "Готово");

    TranslationCache c;
    string v;
    assert(!c.lookup("hello", "en", "ru", v));
    c.put("hello", "en", "ru", "привет");
    assert(c.lookup("hello", "en", "ru", v) && v == "привет");
}
