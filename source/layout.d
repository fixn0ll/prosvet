module layout;

import ocr_engine : OcrLine, RectI, TextBlock;
import std.algorithm.comparison : max, min;
import std.algorithm.sorting : sort;
import std.math : abs;

/// Groups OCR lines into coherent paragraphs / message blocks for better translation context.
TextBlock[] groupOcrLines(const(OcrLine)[] rawLines) {
    if (rawLines.length == 0) return null;

    auto lines = rawLines.dup;
    // Sort top-to-bottom, then left-to-right
    lines.sort!((a, b) {
        int dy = a.rect.y - b.rect.y;
        int tol = max(4, min(a.rect.h, b.rect.h) / 2);
        if (abs(dy) > tol) return a.rect.y < b.rect.y;
        return a.rect.x < b.rect.x;
    });

    TextBlock[] blocks;
    foreach (line; lines) {
        if (line.text.length == 0 || line.rect.empty()) continue;

        bool merged = false;
        // Check from most recent block backwards
        for (ptrdiff_t i = cast(ptrdiff_t) blocks.length - 1; i >= 0; --i) {
            auto b = &blocks[i];
            if (canMergeIntoBlock(*b, line)) {
                int newX = min(b.rect.x, line.rect.x);
                int newY = min(b.rect.y, line.rect.y);
                int newR = max(b.rect.right(), line.rect.right());
                int newB = max(b.rect.bottom(), line.rect.bottom());
                b.rect = RectI(newX, newY, newR - newX, newB - newY);
                b.text ~= " " ~ line.text;
                b.avgLineHeight = (b.avgLineHeight * b.lineCount + line.rect.h) / (b.lineCount + 1);
                b.lineCount += 1;
                merged = true;
                break;
            }
        }

        if (!merged) {
            blocks ~= TextBlock(line.rect, line.text, "", line.rect.h, 1);
        }
    }
    return blocks;
}

private bool canMergeIntoBlock(const ref TextBlock block, const ref OcrLine line) nothrow @nogc {
    int refH = max(8, block.avgLineHeight);

    // Font height should be reasonably similar (avoid merging headers with body text)
    int hDiff = abs(line.rect.h - refH);
    if (hDiff > max(6, refH / 2)) return false;

    // Vertical gap from bottom of block to top of new line
    int vGap = line.rect.y - block.rect.bottom();
    if (vGap < -refH / 2 || vGap > cast(int)(refH * 0.85)) return false;

    // Horizontal overlap or close left alignment (typical for Discord messages & web paragraphs)
    int overlap = min(block.rect.right(), line.rect.right()) - max(block.rect.x, line.rect.x);
    int leftDiff = abs(block.rect.x - line.rect.x);
    if (overlap > 0 || leftDiff <= refH * 2) {
        // Guard against merging two separate side-by-side columns with huge horizontal offset
        if (overlap <= 0 && leftDiff > refH * 2) return false;
        return true;
    }
    return false;
}

unittest {
    OcrLine[] lines = [
        OcrLine(RectI(100, 100, 300, 18), "Hello everyone, how are you"),
        OcrLine(RectI(100, 122, 220, 18), "doing today in Discord?"),
        OcrLine(RectI(100, 200, 180, 18), "Separate message below."),
        OcrLine(RectI(500, 100, 150, 18), "Sidebar column"),
    ];
    auto blocks = groupOcrLines(lines);
    assert(blocks.length == 3);
    assert(blocks[0].text == "Hello everyone, how are you doing today in Discord?");
    assert(blocks[0].lineCount == 2);
    assert(blocks[1].text == "Sidebar column");
    assert(blocks[2].text == "Separate message below.");
}
