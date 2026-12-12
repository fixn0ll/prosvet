module ocr_engine;

import capture : CapturedImage;

struct RectI {
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;

    int right() const nothrow @nogc { return x + w; }
    int bottom() const nothrow @nogc { return y + h; }
    bool empty() const nothrow @nogc { return w <= 0 || h <= 0; }
}

struct OcrLine {
    RectI rect;
    string text;
}

struct TextBlock {
    RectI rect;
    string text;
    string translated;
    int avgLineHeight = 14;
    int lineCount = 1;
}

interface OcrEngine {
    string name();
    bool isAvailable();
    OcrLine[] recognize(const ref CapturedImage img, string langTag);
}
