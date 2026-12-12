module inpaint;

import capture : CapturedImage, ensureGdiplus;
import core.stdc.string : memcpy;
import core.sys.windows.windef : INT, UINT;
import ocr_engine : RectI, TextBlock;
import std.algorithm.comparison : clamp, max, min;
import std.algorithm.sorting : sort;
import std.math : abs;
import std.utf : toUTF16;

struct BlockStyle {
    ubyte bgR = 32;
    ubyte bgG = 34;
    ubyte bgB = 37;
    ubyte bgA = 250;
    ubyte fgR = 242;
    ubyte fgG = 243;
    ubyte fgB = 245;
    bool isComplexBg = false;
}

struct RenderOptions {
    string fontName = "Segoe UI";
    int minFontSize = 10;
    int maxFontSize = 36;
    int overlayOpacity = 250;
    int padPx = 3;
    bool blurComplexBg = true;
}

/// Samples a 2px perimeter ring around `rect` to determine median background color,
/// background complexity (for games/images), and high-contrast text color.
BlockStyle analyzeBlockStyle(const ref CapturedImage img, RectI rect, int opacity = 250) {
    BlockStyle s;
    s.bgA = cast(ubyte) clamp(opacity, 80, 255);
    if (!img.valid() || rect.empty()) return s;

    ubyte[] rs, gs, bs;
    rs.reserve(256);
    gs.reserve(256);
    bs.reserve(256);

    void samplePx(int px, int py) {
        if (px < 0 || py < 0 || px >= img.width || py >= img.height) return;
        size_t idx = (cast(size_t) py * img.width + px) * 4;
        bs ~= img.bgra[idx];
        gs ~= img.bgra[idx + 1];
        rs ~= img.bgra[idx + 2];
    }

    int x0 = max(0, rect.x - 2);
    int y0 = max(0, rect.y - 2);
    int x1 = min(img.width - 1, rect.right() + 1);
    int y1 = min(img.height - 1, rect.bottom() + 1);

    int stepX = max(1, (x1 - x0) / 32);
    int stepY = max(1, (y1 - y0) / 16);

    for (int x = x0; x <= x1; x += stepX) {
        samplePx(x, y0);
        samplePx(x, y1);
    }
    for (int y = y0; y <= y1; y += stepY) {
        samplePx(x0, y);
        samplePx(x1, y);
    }

    if (rs.length == 0) return s;

    rs.sort();
    gs.sort();
    bs.sort();
    size_t mid = rs.length / 2;
    s.bgR = rs[mid];
    s.bgG = gs[mid];
    s.bgB = bs[mid];

    // Measure color dispersion to detect non-uniform / game backgrounds
    long madSum = 0;
    foreach (i; 0 .. rs.length) {
        madSum += abs(cast(int) rs[i] - cast(int) s.bgR)
                + abs(cast(int) gs[i] - cast(int) s.bgG)
                + abs(cast(int) bs[i] - cast(int) s.bgB);
    }
    double meanMad = cast(double) madSum / (cast(double) rs.length * 3.0);
    s.isComplexBg = meanMad > 26.0;

    // Sample actual foreground (text stroke) color inside `rect` so colored text
    // (e.g. Discord nicknames, links, game subtitles) preserves its original color.
    struct PxSample {
        int dist;
        ubyte r, g, b;
    }
    PxSample[] fgCandidates;
    int innerW = max(1, rect.w);
    int innerH = max(1, rect.h);
    int iStepX = max(1, innerW / 40);
    int iStepY = max(1, innerH / 20);
    int ix0 = max(0, rect.x);
    int iy0 = max(0, rect.y);
    int ix1 = min(img.width - 1, rect.right() - 1);
    int iy1 = min(img.height - 1, rect.bottom() - 1);

    for (int y = iy0; y <= iy1; y += iStepY) {
        for (int x = ix0; x <= ix1; x += iStepX) {
            size_t idx = (cast(size_t) y * img.width + x) * 4;
            ubyte pb = img.bgra[idx];
            ubyte pg = img.bgra[idx + 1];
            ubyte pr = img.bgra[idx + 2];
            int dist = abs(cast(int) pr - cast(int) s.bgR)
                     + abs(cast(int) pg - cast(int) s.bgG)
                     + abs(cast(int) pb - cast(int) s.bgB);
            if (dist >= 65) {
                fgCandidates ~= PxSample(dist, pr, pg, pb);
            }
        }
    }

    if (fgCandidates.length >= 4) {
        // Keep the top 30% most contrasting pixels (pure letter cores, avoiding anti-aliased fringe)
        fgCandidates.sort!((a, b) => a.dist > b.dist);
        size_t topN = max(cast(size_t) 3, fgCandidates.length * 3 / 10);
        ubyte[] frs, fgs, fbs;
        frs.reserve(topN);
        fgs.reserve(topN);
        fbs.reserve(topN);
        foreach (k; 0 .. topN) {
            frs ~= fgCandidates[k].r;
            fgs ~= fgCandidates[k].g;
            fbs ~= fgCandidates[k].b;
        }
        frs.sort();
        fgs.sort();
        fbs.sort();
        size_t fm = topN / 2;
        int fgDist = abs(cast(int) frs[fm] - cast(int) s.bgR)
                   + abs(cast(int) fgs[fm] - cast(int) s.bgG)
                   + abs(cast(int) fbs[fm] - cast(int) s.bgB);
        if (fgDist >= 85) {
            s.fgR = frs[fm];
            s.fgG = fgs[fm];
            s.fgB = fbs[fm];
            return s;
        }
    }

    // Fallback: pick crisp high-contrast foreground color (BT.709 luminance)
    double lum = 0.2126 * s.bgR + 0.7152 * s.bgG + 0.0722 * s.bgB;
    if (lum < 135.0) {
        s.fgR = 242;
        s.fgG = 243;
        s.fgB = 245;
    } else {
        s.fgR = 24;
        s.fgG = 25;
        s.fgB = 28;
    }

    return s;
}

/// Applies a fast box blur to a rectangular patch in-place (for complex/game backgrounds).
private void boxBlurPatch(ref ubyte[] bgra, int imgW, int imgH, RectI r, int radius = 4) {
    int x0 = max(0, r.x);
    int y0 = max(0, r.y);
    int x1 = min(imgW, r.right());
    int y1 = min(imgH, r.bottom());
    int pw = x1 - x0;
    int ph = y1 - y0;
    if (pw <= 1 || ph <= 1) return;

    auto tmp = new ubyte[cast(size_t) pw * ph * 4];
    // Horizontal pass
    for (int y = 0; y < ph; ++y) {
        int sy = y0 + y;
        for (int x = 0; x < pw; ++x) {
            int sumB = 0, sumG = 0, sumR = 0, cnt = 0;
            int kx0 = max(0, x - radius);
            int kx1 = min(pw - 1, x + radius);
            for (int kx = kx0; kx <= kx1; ++kx) {
                size_t si = (cast(size_t) sy * imgW + (x0 + kx)) * 4;
                sumB += bgra[si];
                sumG += bgra[si + 1];
                sumR += bgra[si + 2];
                cnt++;
            }
            size_t di = (cast(size_t) y * pw + x) * 4;
            tmp[di] = cast(ubyte)(sumB / cnt);
            tmp[di + 1] = cast(ubyte)(sumG / cnt);
            tmp[di + 2] = cast(ubyte)(sumR / cnt);
            tmp[di + 3] = 255;
        }
    }
    // Vertical pass
    for (int y = 0; y < ph; ++y) {
        int sy = y0 + y;
        for (int x = 0; x < pw; ++x) {
            int sumB = 0, sumG = 0, sumR = 0, cnt = 0;
            int ky0 = max(0, y - radius);
            int ky1 = min(ph - 1, y + radius);
            for (int ky = ky0; ky <= ky1; ++ky) {
                size_t si = (cast(size_t) ky * pw + x) * 4;
                sumB += tmp[si];
                sumG += tmp[si + 1];
                sumR += tmp[si + 2];
                cnt++;
            }
            size_t di = (cast(size_t) sy * imgW + (x0 + x)) * 4;
            bgra[di] = cast(ubyte)(sumB / cnt);
            bgra[di + 1] = cast(ubyte)(sumG / cnt);
            bgra[di + 2] = cast(ubyte)(sumR / cnt);
            bgra[di + 3] = 255;
        }
    }
}

// GDI+ flat C API for crisp rounded rects & anti-aliased text layout
private {
    struct RectF {
        float X, Y, Width, Height;
    }

    enum INT PixelFormat32bppPARGB = 0xE200B; // Premultiplied ARGB (required by UpdateLayeredWindow)
    enum INT PixelFormat32bppARGB  = 0x26200A;
    enum INT UnitPixel = 2;
    enum INT FontStyleRegular = 0;
    enum INT SmoothingModeAntiAlias = 4;
    enum INT TextRenderingHintAntiAlias = 4;
    enum INT StringFormatFlagsMeasureTrailingSpaces = 0x00000800;

    uint makeArgb(ubyte a, ubyte r, ubyte g, ubyte b) nothrow @nogc {
        return (cast(uint) a << 24) | (cast(uint) r << 16) | (cast(uint) g << 8) | cast(uint) b;
    }

    extern (Windows) {
        int GdipCreateBitmapFromScan0(INT width, INT height, INT stride, INT format, ubyte* scan0, void** bitmap);
        int GdipGetImageGraphicsContext(void* image, void** graphics);
        int GdipSetSmoothingMode(void* graphics, INT mode);
        int GdipSetTextRenderingHint(void* graphics, INT mode);
        int GdipCreateSolidFill(uint color, void** brush);
        int GdipDeleteBrush(void* brush);
        int GdipCreatePath(INT brushMode, void** path);
        int GdipAddPathArc(void* path, float x, float y, float width, float height, float startAngle, float sweepAngle);
        int GdipClosePathFigure(void* path);
        int GdipFillPath(void* graphics, void* brush, void* path);
        int GdipDeletePath(void* path);
        int GdipCreateFontFamilyFromName(const(wchar)* name, void* fontCollection, void** fontFamily);
        int GdipDeleteFontFamily(void* fontFamily);
        int GdipCreateFont(void* fontFamily, float emSize, INT style, INT unit, void** font);
        int GdipDeleteFont(void* font);
        int GdipCreateStringFormat(INT formatAttributes, ushort language, void** format);
        int GdipStringFormatGetGenericTypographic(void** format);
        int GdipCloneStringFormat(const(void)* format, void** newFormat);
        int GdipSetStringFormatFlags(void* format, INT flags);
        int GdipDeleteStringFormat(void* format);
        int GdipMeasureString(void* graphics, const(wchar)* str, INT length, void* font,
                              const(RectF)* layoutRect, void* stringFormat,
                              RectF* boundingBox, INT* codepointsFitted, INT* linesFilled);
        int GdipDrawString(void* graphics, const(wchar)* str, INT length, void* font,
                           const(RectF)* layoutRect, void* stringFormat, void* brush);
        int GdipDeleteGraphics(void* graphics);
        int GdipDisposeImage(void* image);
    }

    void fillRoundedRect(void* g, void* brush, float x, float y, float w, float h, float r) {
        if (w <= 0 || h <= 0) return;
        float rad = min(r, min(w, h) * 0.5f);
        float d = rad * 2.0f;
        void* path = null;
        if (GdipCreatePath(0, &path) != 0 || path is null) return;
        scope (exit) GdipDeletePath(path);

        if (d < 1.0f) {
            d = 1.0f;
        }
        GdipAddPathArc(path, x, y, d, d, 180.0f, 90.0f);
        GdipAddPathArc(path, x + w - d, y, d, d, 270.0f, 90.0f);
        GdipAddPathArc(path, x + w - d, y + h - d, d, d, 0.0f, 90.0f);
        GdipAddPathArc(path, x, y + h - d, d, d, 90.0f, 90.0f);
        GdipClosePathFigure(path);
        GdipFillPath(g, brush, path);
    }

    /// Binary-searches the largest font size in [minSz, maxSz] that fits `wtext` inside `box`.
    float fitFontSize(void* g, void* family, void* fmt, const(wchar)[] wtext,
                      float boxW, float boxH, float initialHint, int minSz, int maxSz) {
        float lo = cast(float) max(8, minSz);
        float hi = cast(float) clamp(cast(int) initialHint, minSz, maxSz);
        if (hi < lo) hi = lo;

        float best = lo;
        // 6 binary-search iterations give <0.5px precision
        for (int iter = 0; iter < 6; ++iter) {
            float mid = (lo + hi) * 0.5f;
            void* font = null;
            if (GdipCreateFont(family, mid, FontStyleRegular, UnitPixel, &font) != 0 || font is null)
                break;
            scope (exit) GdipDeleteFont(font);

            // Measure with unconstrained height to see if wrapped text overflows boxH
            RectF layoutRc = RectF(0, 0, max(16.0f, boxW), 10000.0f);
            RectF measured;
            INT fitted = 0, lines = 0;
            GdipMeasureString(g, wtext.ptr, cast(INT) wtext.length, font, &layoutRc, fmt, &measured, &fitted, &lines);

            if (measured.Height <= boxH + 2.0f && measured.Width <= boxW + 2.0f) {
                best = mid;
                lo = mid;
            } else {
                hi = mid;
            }
        }
        return best;
    }
}

/// Renders translated blocks onto either:
/// - a transparent premultiplied ARGB buffer (`transparentBase = true`, for Win32 UpdateLayeredWindow), or
/// - a copy of `sourceImg` (`transparentBase = false`, for PNG export / --image testing).
ubyte[] renderOverlayBlocks(const ref CapturedImage sourceImg, const(TextBlock)[] blocks,
                            const ref RenderOptions opts, bool transparentBase) {
    if (!sourceImg.valid()) return null;
    ensureGdiplus();

    int w = sourceImg.width;
    int h = sourceImg.height;
    auto outBuf = new ubyte[cast(size_t) w * h * 4];
    if (!transparentBase) {
        memcpy(outBuf.ptr, sourceImg.bgra.ptr, outBuf.length);
    }

    // For complex backgrounds in opaque PNG mode, blur the original patch first
    if (!transparentBase && opts.blurComplexBg) {
        foreach (ref b; blocks) {
            if (b.translated.length == 0) continue;
            auto st = analyzeBlockStyle(sourceImg, b.rect, opts.overlayOpacity);
            if (st.isComplexBg) {
                RectI padded = RectI(
                    max(0, b.rect.x - opts.padPx),
                    max(0, b.rect.y - opts.padPx),
                    min(w - max(0, b.rect.x - opts.padPx), b.rect.w + opts.padPx * 2),
                    min(h - max(0, b.rect.y - opts.padPx), b.rect.h + opts.padPx * 2)
                );
                boxBlurPatch(outBuf, w, h, padded, 4);
            }
        }
    }

    int pixFmt = transparentBase ? PixelFormat32bppPARGB : PixelFormat32bppARGB;
    void* bmp = null;
    if (GdipCreateBitmapFromScan0(w, h, w * 4, pixFmt, outBuf.ptr, &bmp) != 0 || bmp is null) {
        return outBuf;
    }
    scope (exit) GdipDisposeImage(bmp);

    void* g = null;
    if (GdipGetImageGraphicsContext(bmp, &g) != 0 || g is null) {
        return outBuf;
    }
    scope (exit) GdipDeleteGraphics(g);

    GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
    GdipSetTextRenderingHint(g, TextRenderingHintAntiAlias);

    void* family = null;
    if (opts.fontName == "Segoe UI") {
        // Prefer crisp Windows 11 UI font when available, fall back to Segoe UI
        auto win11Font = "Segoe UI Variable Text\0"w;
        GdipCreateFontFamilyFromName(win11Font.ptr, null, &family);
    }
    if (family is null) {
        auto wFontName = toUTF16(opts.fontName ~ "\0");
        GdipCreateFontFamilyFromName(wFontName.ptr, null, &family);
    }
    if (family is null) {
        auto fallback = "Arial\0"w;
        GdipCreateFontFamilyFromName(fallback.ptr, null, &family);
    }
    if (family is null) return outBuf;
    scope (exit) GdipDeleteFontFamily(family);

    // GenericTypographic removes GDI+'s bloated internal padding so text aligns 1:1 and stays readable
    void* baseFmt = null;
    void* fmt = null;
    if (GdipStringFormatGetGenericTypographic(&baseFmt) == 0 && baseFmt !is null) {
        GdipCloneStringFormat(baseFmt, &fmt);
    }
    if (fmt is null) {
        GdipCreateStringFormat(0, 0, &fmt);
    }
    scope (exit) if (fmt !is null) GdipDeleteStringFormat(fmt);

    foreach (ref b; blocks) {
        if (b.translated.length == 0 || b.rect.empty()) continue;

        auto st = analyzeBlockStyle(sourceImg, b.rect, opts.overlayOpacity);
        int pad = max(2, opts.padPx);
        float rx = cast(float) max(0, b.rect.x - pad);
        float ry = cast(float) max(0, b.rect.y - pad);
        // Allow small right slack (+12px if inside bounds) so slightly longer RU text keeps native font size
        float rw = cast(float) min(w - cast(int) rx, b.rect.w + pad * 2 + 12);
        float rh = cast(float) min(h - cast(int) ry, b.rect.h + pad * 2 + 2);

        // 1. Paint over the original text
        ubyte fillAlpha = st.isComplexBg ? cast(ubyte) min(235, cast(int) st.bgA) : st.bgA;
        void* bgBrush = null;
        if (GdipCreateSolidFill(makeArgb(fillAlpha, st.bgR, st.bgG, st.bgB), &bgBrush) == 0 && bgBrush !is null) {
            scope (exit) GdipDeleteBrush(bgBrush);
            fillRoundedRect(g, bgBrush, rx, ry, rw, rh, 4.0f);
        }

        // 2. Fit & draw translated text (WinRT box height is tight cap-height, so em-size hint is ~1.18x)
        auto wtext = toUTF16(b.translated);
        float hintSize = cast(float) max(opts.minFontSize, cast(int)(b.avgLineHeight * 1.18));
        float fontSize = fitFontSize(g, family, fmt, wtext, rw - 4.0f, rh + 2.0f, hintSize, opts.minFontSize, opts.maxFontSize);

        void* font = null;
        if (GdipCreateFont(family, fontSize, FontStyleRegular, UnitPixel, &font) == 0 && font !is null) {
            scope (exit) GdipDeleteFont(font);
            void* fgBrush = null;
            if (GdipCreateSolidFill(makeArgb(255, st.fgR, st.fgG, st.fgB), &fgBrush) == 0 && fgBrush !is null) {
                scope (exit) GdipDeleteBrush(fgBrush);
                RectF textRc = RectF(rx + 2.0f, ry + 1.0f, max(4.0f, rw - 4.0f), max(4.0f, rh + 6.0f));
                GdipDrawString(g, wtext.ptr, cast(INT) wtext.length, font, &textRc, fmt, fgBrush);
            }
        }
    }

    return outBuf;
}

unittest {
    // Dark Discord-like background (#313338) should yield light foreground text
    CapturedImage img;
    img.width = 40;
    img.height = 40;
    img.bgra = new ubyte[40 * 40 * 4];
    for (size_t i = 0; i < img.bgra.length; i += 4) {
        img.bgra[i]     = 0x38; // B
        img.bgra[i + 1] = 0x33; // G
        img.bgra[i + 2] = 0x31; // R
        img.bgra[i + 3] = 0xFF; // A
    }
    auto st = analyzeBlockStyle(img, RectI(10, 10, 20, 14), 250);
    assert(st.bgR == 0x31 && st.bgG == 0x33 && st.bgB == 0x38);
    assert(!st.isComplexBg);
    assert(st.fgR > 200 && st.fgG > 200 && st.fgB > 200);

    // Colored Discord link/nickname (#5865F2) inside the box should be preserved
    for (int y = 12; y <= 20; ++y) {
        for (int x = 12; x <= 26; ++x) {
            size_t idx = (cast(size_t) y * 40 + x) * 4;
            img.bgra[idx]     = 0xF2; // B
            img.bgra[idx + 1] = 0x65; // G
            img.bgra[idx + 2] = 0x58; // R
        }
    }
    auto stColored = analyzeBlockStyle(img, RectI(10, 10, 20, 14), 250);
    assert(stColored.fgR == 0x58 && stColored.fgG == 0x65 && stColored.fgB == 0xF2);
}
