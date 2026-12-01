// Bakes an antialiased bitmap font from a system monospace face via CoreText.
//
// Emits two files, both committed so the build itself needs neither this tool
// nor macOS:
//   src/font.dat      raw 8-bit coverage, one byte per pixel
//   src/font_data.zig metrics, ligature table and codepoint->glyph index table
//
// Matches Tabby's macOS font rendering: JetBrains Mono Medium (500) for normal
// text, ExtraBold (800) for bold, 14pt default, macOS CoreGraphics sRGB font
// smoothing, and JetBrains Mono programming ligatures.
//
//   cc -O2 -o /tmp/genfont tools/genfont.c -lm -framework CoreText \
//      -framework CoreGraphics -framework CoreFoundation && /tmp/genfont
//
// Pass codepoints as arguments to dump them as ASCII art instead.

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Weight bits.
#define W_REGULAR 1
#define W_BOLD    2
#define W_MEDIUM  4

// JetBrains Mono: advance 0.60em, ascent 1.02em, descent 0.30em. The cell is
// the advance by the full ascent plus descent, so descenders are not clipped.
#define ADVANCE_EM 0.60
#define LINE_EM    1.32

static const char *face_name(int bit) {
    return bit == W_REGULAR ? "JetBrainsMono-Medium"
         : bit == W_BOLD    ? "JetBrainsMono-ExtraBold"
                            : "JetBrainsMono-Medium";
}

static const char *weight_name(int bit) {
    return bit == W_REGULAR ? "regular" : bit == W_BOLD ? "bold" : "medium";
}

// Point sizes the terminal can be set to, and the interface sizes that go with
// them -- one step down, so tab labels read smaller than terminal text.
// Default is the middle entry (14pt), matching Tabby's default font size.
static const int term_points[] = {12, 14, 16};
static const int ui_points[] = {11, 12, 14};
#define NTERM ((int)(sizeof(term_points) / sizeof(term_points[0])))
#define NUI ((int)(sizeof(ui_points) / sizeof(ui_points[0])))
#define NDENSITY 2

typedef struct { int w, h, weights, points, density; } Cell;

static int cell_w(int points, int density) {
    return (int)(ADVANCE_EM * points * density + 0.5);
}

static int cell_h(int points, int density) {
    return (int)(LINE_EM * points * density + 0.5);
}

/// Every (cell, weight) section, in the order they are written.
static int buildCells(Cell *out) {
    int n = 0;
    for (int d = 1; d <= NDENSITY; d++) {
        for (int i = 0; i < NUI; i++) {
            out[n++] = (Cell){cell_w(ui_points[i], d), cell_h(ui_points[i], d),
                              W_MEDIUM, ui_points[i], d};
        }
        for (int i = 0; i < NTERM; i++) {
            out[n++] = (Cell){cell_w(term_points[i], d), cell_h(term_points[i], d),
                              W_REGULAR | W_BOLD, term_points[i], d};
        }
    }
    return n;
}

typedef struct { unsigned int lo, hi; } Range;

static const Range ranges[] = {
    {0x0020, 0x007E}, // ASCII printable
    {0x00A0, 0x00FF}, // Latin-1 supplement
    {0x0100, 0x017F}, // Latin Extended-A
    {0x0370, 0x03FF}, // Greek (lambda prompts)
    {0x0400, 0x045F}, // Cyrillic
    {0x2010, 0x205E}, // general punctuation: dashes, quotes, bullets, ‰ ‹ › ‼ ⁉
    {0x20A0, 0x20C0}, // currency: € ₽ ₿
    {0x2100, 0x21FF}, // letterlike (ℹ ™ №), number forms, arrows
    {0x2200, 0x22FF}, // math operators
    {0x2300, 0x23FF}, // misc technical: ⌘ ⌥ ⏎ ⎿ ⏳ ⏺
    {0x2460, 0x24FF}, // enclosed alphanumerics
    {0x2500, 0x257F}, // box drawing
    {0x2580, 0x259F}, // block elements
    {0x25A0, 0x25FF}, // geometric shapes
    {0x2600, 0x27BF}, // misc symbols and dingbats (agnoster uses several)
    {0x27F0, 0x27FF}, // supplemental arrows-A
    {0x2800, 0x28FF}, // Braille progress spinners (npm and other package managers)
    {0x2900, 0x297F}, // supplemental arrows-B
    {0x2B00, 0x2B59}, // misc symbols and arrows: ⬆ ⬛ ⭐ ⭕
    {0xE0A0, 0xE0B3}, // Powerline: branch, padlock, separators
    {0xF8FF, 0xF8FF}, // macOS Apple menu symbol
    {0xFFFD, 0xFFFD}, // replacement character, for malformed UTF-8
    // shortcut: emoji occupy one monochrome cell; add wide cells when alignment or color matters.
    {0x1F300, 0x1F64F}, // misc symbols and pictographs, emoticons
    {0x1F680, 0x1F6FF}, // transport and map
    {0x1F7E0, 0x1F7EB}, // coloured circles and squares: 🟢 🟡 🟥
    {0x1F900, 0x1F9FF}, // supplemental symbols and pictographs
    {0x1FA70, 0x1FAFF}, // symbols and pictographs extended-A
};
static const int nranges = sizeof(ranges) / sizeof(ranges[0]);

// Common JetBrains Mono programming ligatures (3-char checked before 2-char).
// Each is shaped via CoreText and sliced into `strlen(seq)` cell-sized glyphs
// appended to font.dat so the renderer draws them through the same glyph cache.
static const char *const ligatures[] = {
    // 3-character ligatures
    "===", "!==", "==>", "<==", "<=>", "-->", "<--", "<->",
    "...", "///", "###", "---", "~~~", "<<=", ">>=", "::=",
    "<<<", ">>>", "=/=",
    // 2-character ligatures
    "->", "=>", "<-", "!=", "==", "<=", ">=", "::", ":=",
    "&&", "||", "//", "/*", "*/", "++", "--", "<<", ">>",
    "..", "|>", "<|", "??", "?.", "+=", "-=", "*=", "/=",
    "**", "|=", "&=", "~=", "~~", "<>", "!!", "##", "~>",
    "<~", "</", "/>",
};
static const int nligatures = sizeof(ligatures) / sizeof(ligatures[0]);

// Block elements are pure geometry, and font outlines do not always line up
// with a character cell. Draw them by hand so adjacent cells tile seamlessly.
static int blockGlyph(unsigned int cp, int w, int h, unsigned char *out) {
    if (cp < 0x2580 || cp > 0x259F) return 0;
    memset(out, 0, (size_t)w * h);

    #define EIGHTH_H(n) ((h) * (n) / 8)
    #define EIGHTH_W(n) ((w) * (n) / 8)
    #define FILL(x0, y0, x1, y1)                                    \
        for (int y = (y0); y < (y1); y++)                           \
            for (int x = (x0); x < (x1); x++) out[y * w + x] = 255

    if (cp == 0x2580) { FILL(0, 0, w, h / 2); return 1; }
    if (cp >= 0x2581 && cp <= 0x2588) {          // lower 1/8 .. full block
        int rows = EIGHTH_H((int)(cp - 0x2580));
        FILL(0, h - rows, w, h);
        return 1;
    }
    if (cp >= 0x2589 && cp <= 0x258F) {          // left 7/8 .. left 1/8
        int cols = EIGHTH_W(8 - (int)(cp - 0x2588));
        FILL(0, 0, cols, h);
        return 1;
    }
    if (cp == 0x2590) { FILL(w / 2, 0, w, h); return 1; }
    if (cp >= 0x2591 && cp <= 0x2593) {          // 25% / 50% / 75% shade
        unsigned char v = (cp == 0x2591) ? 64 : (cp == 0x2592) ? 128 : 191;
        memset(out, v, (size_t)w * h);
        return 1;
    }
    if (cp == 0x2594) { FILL(0, 0, w, EIGHTH_H(1) > 0 ? EIGHTH_H(1) : 1); return 1; }
    if (cp == 0x2595) {
        int c = EIGHTH_W(1) > 0 ? EIGHTH_W(1) : 1;
        FILL(w - c, 0, w, h);
        return 1;
    }

    static const unsigned char quad[10] = {
        0x4, 0x8, 0x1, 0xD, 0x9, 0x7, 0xB, 0x2, 0x6, 0xE,
    };
    unsigned char q = quad[cp - 0x2596];
    if (q & 0x1) { FILL(0, 0, w / 2, h / 2); }
    if (q & 0x2) { FILL(w / 2, 0, w, h / 2); }
    if (q & 0x4) { FILL(0, h / 2, w / 2, h); }
    if (q & 0x8) { FILL(w / 2, h / 2, w, h); }
    #undef FILL
    #undef EIGHTH_H
    #undef EIGHTH_W
    return 1;
}

static double edgeDistance(double px, double py, double ax, double ay,
                           double bx, double by) {
    double vx = bx - ax, vy = by - ay;
    double wx = px - ax, wy = py - ay;
    double len2 = vx * vx + vy * vy;
    double t = len2 > 0 ? (wx * vx + wy * vy) / len2 : 0;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    double dx = px - (ax + t * vx), dy = py - (ay + t * vy);
    return sqrt(dx * dx + dy * dy);
}

static int insideTriangle(double px, double py, const double v[6]) {
    double d1 = (px - v[2]) * (v[1] - v[3]) - (v[0] - v[2]) * (py - v[3]);
    double d2 = (px - v[4]) * (v[3] - v[5]) - (v[2] - v[4]) * (py - v[5]);
    double d3 = (px - v[0]) * (v[5] - v[1]) - (v[4] - v[0]) * (py - v[1]);
    int neg = (d1 < 0) || (d2 < 0) || (d3 < 0);
    int pos = (d1 > 0) || (d2 > 0) || (d3 > 0);
    return !(neg && pos);
}

static int powerlineGlyph(unsigned int cp, int w, int h, unsigned char *out) {
    if (cp < 0xE0A0 || cp > 0xE0B3) return 0;
    memset(out, 0, (size_t)w * h);
    const int SS = 4;
    double stroke = w / 7.0;
    if (stroke < 1.0) stroke = 1.0;

    double right[6] = {0, 0, 0, (double)h, (double)w, h / 2.0};
    double left[6] = {(double)w, 0, (double)w, (double)h, 0, h / 2.0};
    const double *tri = NULL;
    int solid = 0;
    if (cp == 0xE0B0) { tri = right; solid = 1; }
    else if (cp == 0xE0B1) { tri = right; solid = 0; }
    else if (cp == 0xE0B2) { tri = left; solid = 1; }
    else if (cp == 0xE0B3) { tri = left; solid = 0; }

    if (tri) {
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                int hits = 0;
                for (int sy = 0; sy < SS; sy++) {
                    for (int sx = 0; sx < SS; sx++) {
                        double px = x + (sx + 0.5) / SS;
                        double py = y + (sy + 0.5) / SS;
                        if (solid) {
                            if (insideTriangle(px, py, tri)) hits++;
                        } else {
                            double d1 = edgeDistance(px, py, tri[0], tri[1], tri[4], tri[5]);
                            double d2 = edgeDistance(px, py, tri[2], tri[3], tri[4], tri[5]);
                            if (d1 <= stroke / 2 || d2 <= stroke / 2) hits++;
                        }
                    }
                }
                out[y * w + x] = (unsigned char)(hits * 255 / (SS * SS));
            }
        }
        return 1;
    }

    #define PLOT(xx, yy, val)                                                \
        do {                                                                 \
            int _px = (int)(xx), _py = (int)(yy);                            \
            if (_px >= 0 && _px < w && _py >= 0 && _py < h &&                \
                out[_py * w + _px] < (val))                                  \
                out[_py * w + _px] = (val);                                  \
        } while (0)
    #define BOX(x0, y0, x1, y1)                                              \
        for (int _by = (int)(y0); _by < (int)(y1); _by++)                    \
            for (int _bx = (int)(x0); _bx < (int)(x1); _bx++)                \
                PLOT(_bx, _by, 255)

    double u = w / 8.0;
    double v = h / 16.0;

    if (cp == 0xE0A0) {           // git branch: a stem with a fork
        double t = u < 1 ? 1 : u;
        BOX(2 * u, 4 * v, 2 * u + t, 12 * v);
        BOX(5 * u, 4 * v, 5 * u + t, 7 * v);
        BOX(2 * u, 7 * v, 5 * u + t, 7 * v + t);
        BOX(1.5 * u, 3 * v, 3 * u, 4 * v);
        BOX(1.5 * u, 12 * v, 3 * u, 13 * v);
        BOX(4.5 * u, 3 * v, 6 * u, 4 * v);
        return 1;
    }
    if (cp == 0xE0A1) {           // line number: three stacked rules
        for (int i = 0; i < 3; i++) {
            BOX(1.5 * u, (4 + 3 * i) * v, 2.5 * u, (5 + 3 * i) * v);
            BOX(3.5 * u, (4 + 3 * i) * v, 7 * u, (5 + 3 * i) * v);
        }
        return 1;
    }
    if (cp == 0xE0A2) {           // padlock: shackle over a body
        double t = u < 1 ? 1 : u;
        BOX(2 * u, 8 * v, 6 * u, 13 * v);
        BOX(2.5 * u, 4 * v, 2.5 * u + t, 8 * v);
        BOX(5.5 * u - t, 4 * v, 5.5 * u, 8 * v);
        BOX(2.5 * u, 4 * v, 5.5 * u, 4 * v + t);
        return 1;
    }
    #undef PLOT
    #undef BOX
    return 1;
}

/// Creates a font by PostScript name, refusing a substitute.
static CTFontRef makeFont(const char *name, double size) {
    CFStringRef n = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    CTFontRef f = CTFontCreateWithName(n, size, NULL);
    CFRelease(n);
    if (!f) {
        fprintf(stderr, "font '%s' is not installed\n", name);
        exit(1);
    }

    CFStringRef got = CTFontCopyPostScriptName(f);
    char actual[256] = {0};
    CFStringGetCString(got, actual, sizeof actual, kCFStringEncodingUTF8);
    CFRelease(got);

    if (strcmp(actual, name) != 0) {
        fprintf(stderr,
                "font '%s' is not installed -- CoreText substituted '%s'.\n"
                "Install it before regenerating:\n"
                "  brew install --cask font-jetbrains-mono\n"
                "The committed src/font.dat already carries the glyphs, so this\n"
                "is only needed to re-bake them.\n",
                name, actual);
        exit(1);
    }
    return f;
}

/// The point size at which `font`'s advance width is `target` pixels.
static double sizeForAdvance(const char *name, double target) {
    const double probe = 100.0;
    CTFontRef f = makeFont(name, probe);
    UniChar m = 'M';
    CGGlyph g = 0;
    CTFontGetGlyphsForCharacters(f, &m, &g, 1);
    CGSize adv;
    CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &g, &adv, 1);
    CFRelease(f);
    if (adv.width <= 0) return target / 0.6;
    return probe * target / adv.width;
}

/// Picks the natural `points * density` when its advance fits inside `w`,
/// falling back to `sizeForAdvance` so wide glyphs never clip on the cell edge.
static double fontSizeForCell(const char *name, int points, int density, int w) {
    double natural = (double)(points * density);
    double max_fit = sizeForAdvance(name, (double)w);
    return natural <= max_fit ? natural : max_fit;
}

/// Measures the monospace advance width of `font` in pixels.
static double fontAdvance(CTFontRef font) {
    UniChar m = 'M';
    CGGlyph g = 0;
    CTFontGetGlyphsForCharacters(font, &m, &g, 1);
    CGSize adv = {0, 0};
    CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &g, &adv, 1);
    return adv.width;
}

/// Creates an opaque sRGB bitmap context with macOS native font smoothing on.
/// CoreGraphics only applies Apple font smoothing (stem thickening + sRGB AA,
/// matching Chromium / Tabby on macOS) into an opaque RGB context.
static CGContextRef createSmoothContext(unsigned char *rgba, int w, int h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        rgba, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;

    CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, w, h));
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, true);
    CGContextSetShouldSmoothFonts(ctx, true);
    CGContextSetAllowsFontSubpixelPositioning(ctx, true);
    CGContextSetShouldSubpixelPositionFonts(ctx, true);
    return ctx;
}

static void extractLuma(const unsigned char *rgba, unsigned char *out, int count) {
    for (int i = 0; i < count; i++) {
        // BGRA in host (little-endian) byte order.
        int b = rgba[i * 4 + 0];
        int g = rgba[i * 4 + 1];
        int r = rgba[i * 4 + 2];
        out[i] = (unsigned char)((r * 77 + g * 150 + b * 29 + 128) >> 8);
    }
}

/// Rasterizes one codepoint into `w`x`h` 8-bit coverage. Returns 0 when the
/// face has no glyph for it.
static int rasterize(CTFontRef font, unsigned int cp, int w, int h,
                     double x_off, double baseline, unsigned char *out) {
    UniChar chars[2];
    CFIndex nchars = 1;
    if (cp < 0x10000) {
        chars[0] = (UniChar)cp;
    } else {
        unsigned int v = cp - 0x10000;
        chars[0] = (UniChar)(0xD800 + (v >> 10));
        chars[1] = (UniChar)(0xDC00 + (v & 0x3FF));
        nchars = 2;
    }
    CGGlyph glyphs[2] = {0, 0};
    CTFontRef use = font;
    CTFontRef owned = NULL;
    double scale = 1.0, dx = 0.0, dy = 0.0;

    if (!CTFontGetGlyphsForCharacters(font, chars, glyphs, nchars) || glyphs[0] == 0) {
        CFStringRef str = CFStringCreateWithCharacters(NULL, chars, nchars);
        owned = CTFontCreateForString(font, str, CFRangeMake(0, nchars));
        CFRelease(str);
        if (!owned) return 0;
        CFStringRef ps = CTFontCopyPostScriptName(owned);
        int last_resort = CFStringCompare(ps, CFSTR("LastResort"), 0) == kCFCompareEqualTo;
        CFRelease(ps);
        if (last_resort ||
            !CTFontGetGlyphsForCharacters(owned, chars, glyphs, nchars) || glyphs[0] == 0) {
            CFRelease(owned);
            return 0;
        }
        use = owned;
        CGRect bounds = CTFontGetBoundingRectsForGlyphs(
            use, kCTFontOrientationHorizontal, glyphs, NULL, 1);
        if (bounds.size.width <= 0 || bounds.size.height <= 0) {
            CFRelease(owned);
            return 0;
        }
        double margin = 0.88;
        double sx = w * margin / bounds.size.width;
        double sy = h * margin / bounds.size.height;
        scale = sx < sy ? sx : sy;
        dx = (w - bounds.size.width * scale) / 2.0 - bounds.origin.x * scale;
        dy = (h - bounds.size.height * scale) / 2.0 - bounds.origin.y * scale;
    }

    unsigned char *rgba = calloc((size_t)w * h, 4);
    if (!rgba) {
        if (owned) CFRelease(owned);
        return 0;
    }
    CGContextRef ctx = createSmoothContext(rgba, w, h);
    if (!ctx) {
        free(rgba);
        if (owned) CFRelease(owned);
        return 0;
    }

    CGPoint pos;
    if (use == font) {
        pos = CGPointMake(x_off, baseline);
    } else {
        CGContextTranslateCTM(ctx, dx, dy);
        CGContextScaleCTM(ctx, scale, scale);
        pos = CGPointMake(0.0, 0.0);
    }
    CTFontDrawGlyphs(use, glyphs, &pos, 1, ctx);
    CGContextRelease(ctx);
    if (owned) CFRelease(owned);

    extractLuma(rgba, out, w * h);
    free(rgba);

    for (int i = 0; i < w * h; i++) {
        if (out[i]) return 1;
    }
    return cp == 0x20;
}

/// Shapes a multi-character ligature via CoreText and slices the result into
/// `len` consecutive `w`x`h` cell bitmaps written into `out_cells`.
static void rasterizeLigature(CTFontRef font, const char *seq, int w, int h,
                              double baseline, unsigned char *out_cells) {
    int len = (int)strlen(seq);
    int total_w = w * len;
    unsigned char *rgba = calloc((size_t)total_w * h, 4);
    unsigned char *luma = calloc((size_t)total_w * h, 1);
    CGContextRef ctx = createSmoothContext(rgba, total_w, h);
    if (ctx) {
        CFStringRef s = CFStringCreateWithCString(NULL, seq, kCFStringEncodingUTF8);
        int two = 2;
        CFNumberRef lig = CFNumberCreate(NULL, kCFNumberIntType, &two);
        const void *keys[] = {
            kCTFontAttributeName,
            kCTLigatureAttributeName,
            kCTForegroundColorFromContextAttributeName,
        };
        const void *vals[] = { font, lig, kCFBooleanTrue };
        CFDictionaryRef attrs = CFDictionaryCreate(
            NULL, keys, vals, 3,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        CFAttributedStringRef astr = CFAttributedStringCreate(NULL, s, attrs);
        CTLineRef line = CTLineCreateWithAttributedString(astr);

        double line_w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        double x_off = (total_w - line_w) / 2.0;
        CGContextSetTextPosition(ctx, x_off, baseline);
        CTLineDraw(line, ctx);

        CFRelease(line);
        CFRelease(astr);
        CFRelease(attrs);
        CFRelease(lig);
        CFRelease(s);
        CGContextRelease(ctx);
        extractLuma(rgba, luma, total_w * h);
    }

    for (int c = 0; c < len; c++) {
        unsigned char *dst = out_cells + (size_t)c * w * h;
        for (int y = 0; y < h; y++) {
            memcpy(dst + (size_t)y * w, luma + (size_t)y * total_w + (size_t)c * w, (size_t)w);
        }
    }
    free(luma);
    free(rgba);
}

static void dump(unsigned char *g, int w, int h, unsigned int cp) {
    static const char ramp[] = " .:-=+*#%@";
    fprintf(stderr, "U+%04X (%dx%d)\n", cp, w, h);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            fputc(ramp[g[y * w + x] * 9 / 255], stderr);
        }
        fputc('\n', stderr);
    }
}

int main(int argc, char **argv) {
    int range_glyphs = 0;
    for (int i = 0; i < nranges; i++) range_glyphs += (int)(ranges[i].hi - ranges[i].lo + 1);
    int lig_glyphs = 0;
    for (int i = 0; i < nligatures; i++) lig_glyphs += (int)strlen(ligatures[i]);
    const int total = range_glyphs + lig_glyphs;

    Cell cells[(NTERM + NUI) * NDENSITY];
    const int ncells = buildCells(cells);

    if (argc > 1) {
        const int pt = term_points[NTERM / 2];
        const int w = cell_w(pt, 2), h = cell_h(pt, 2);
        const char *face = face_name(W_REGULAR);
        CTFontRef f = makeFont(face, fontSizeForCell(face, pt, 2, w));
        const double x_off = (w - fontAdvance(f)) / 2.0;
        const double baseline = (h - (CTFontGetAscent(f) + CTFontGetDescent(f))) / 2.0 +
                                CTFontGetDescent(f);
        unsigned char *g = malloc((size_t)w * h);
        for (int i = 1; i < argc; i++) {
            unsigned int cp = (unsigned int)strtol(argv[i], NULL, 0);
            if (!blockGlyph(cp, w, h, g) && !powerlineGlyph(cp, w, h, g)) {
                rasterize(f, cp, w, h, x_off, baseline, g);
            }
            dump(g, w, h, cp);
        }
        free(g);
        CFRelease(f);
        return 0;
    }

    for (int bit = W_REGULAR; bit <= W_MEDIUM; bit <<= 1) {
        CFRelease(makeFont(face_name(bit), 100));
    }

    FILE *dat = fopen("src/font.dat", "wb");
    if (!dat) { perror("src/font.dat"); return 1; }

    long offset = 0;
    struct { long offset; int w, h, weight, points, density; } sections[(NTERM + NUI) * NDENSITY * 2];
    int nsections = 0;

    for (int c = 0; c < ncells; c++) {
        const int w = cells[c].w, h = cells[c].h;
        unsigned char *g = malloc((size_t)w * h);
        unsigned char *lig_buf = malloc((size_t)w * h * 4);

        for (int bit = W_REGULAR; bit <= W_MEDIUM; bit <<= 1) {
            if (!(cells[c].weights & bit)) continue;

            const char *face = face_name(bit);
            CTFontRef font = makeFont(face, fontSizeForCell(face, cells[c].points, cells[c].density, w));
            if (!font) { fprintf(stderr, "%s not found\n", face); return 1; }
            const double x_off = (w - fontAdvance(font)) / 2.0;
            const double baseline =
                (h - (CTFontGetAscent(font) + CTFontGetDescent(font))) / 2.0 +
                CTFontGetDescent(font);

            sections[nsections++] = (typeof(sections[0])){
                offset, w, h, bit, cells[c].points, cells[c].density,
            };

            int missing = 0;
            for (int i = 0; i < nranges; i++) {
                for (unsigned int cp = ranges[i].lo; cp <= ranges[i].hi; cp++) {
                    if (!blockGlyph(cp, w, h, g) && !powerlineGlyph(cp, w, h, g)) {
                        if (!rasterize(font, cp, w, h, x_off, baseline, g)) {
                            memset(g, 0, (size_t)w * h);
                            missing++;
                        }
                    }
                    fwrite(g, 1, (size_t)w * h, dat);
                    offset += w * h;
                }
            }
            for (int i = 0; i < nligatures; i++) {
                int len = (int)strlen(ligatures[i]);
                rasterizeLigature(font, ligatures[i], w, h, baseline, lig_buf);
                fwrite(lig_buf, 1, (size_t)len * w * h, dat);
                offset += (long)len * w * h;
            }
            fprintf(stderr, "%2dpt@%dx %2dx%-2d %-8s: %d/%d blank (+%d lig cells)\n",
                    cells[c].points, cells[c].density, w, h,
                    weight_name(bit), missing, range_glyphs, lig_glyphs);
            CFRelease(font);
        }
        free(lig_buf);
        free(g);
    }
    fclose(dat);

    FILE *out = fopen("src/font_data.zig", "w");
    if (!out) { perror("src/font_data.zig"); return 1; }
    fprintf(out, "// Generated by tools/genfont.c -- do not edit by hand.\n");
    fprintf(out, "//\n");
    fprintf(out, "// The glyph data this indexes is rasterized from JetBrains Mono:\n");
    fprintf(out, "//   Copyright 2020 The JetBrains Mono Project Authors\n");
    fprintf(out, "//   https://github.com/JetBrains/JetBrainsMono\n");
    fprintf(out, "// It is a Modified Version of that Font Software and is licensed under\n");
    fprintf(out, "// the SIL Open Font License 1.1 -- see NOTICE and licenses/ -- not under\n");
    fprintf(out, "// ztabb's MIT licence.\n");
    fprintf(out, "// Glyph coverage lives in font.dat: %d glyphs per section,\n", total);
    fprintf(out, "// one byte per pixel, sections listed below.\n");
    fprintf(out, "// Baked from JetBrains Mono (Medium 500 / ExtraBold 800, macOS smoothing).\n\n");
    fprintf(out, "pub const range_glyph_count: usize = %d;\n", range_glyphs);
    fprintf(out, "pub const glyph_count: usize = %d;\n\n", total);
    fprintf(out, "/// 0 = regular (Medium 500), 1 = bold (ExtraBold 800), 2 = medium (UI 500).\n");
    fprintf(out, "pub const Section = struct {\n");
    fprintf(out, "    w: u32,\n    h: u32,\n    weight: u8,\n");
    fprintf(out, "    /// Point size this section was rasterized for, at 1x.\n");
    fprintf(out, "    points: u32,\n    density: u32,\n    offset: usize,\n};\n\n");
    fprintf(out, "pub const sections = [_]Section{\n");
    for (int i = 0; i < nsections; i++) {
        int wi = sections[i].weight == W_REGULAR ? 0
               : sections[i].weight == W_BOLD ? 1 : 2;
        fprintf(out, "    .{ .w = %d, .h = %d, .weight = %d, .points = %d, .density = %d, .offset = %ld },\n",
                sections[i].w, sections[i].h, wi, sections[i].points,
                sections[i].density, sections[i].offset);
    }
    fprintf(out, "};\n\n");
    fprintf(out, "/// Terminal point sizes, smallest first; the middle one is the default.\n");
    fprintf(out, "pub const term_points = [_]u32{");
    for (int i = 0; i < NTERM; i++) fprintf(out, "%s%d", i ? ", " : " ", term_points[i]);
    fprintf(out, " };\n");
    fprintf(out, "/// The interface size that goes with each terminal size.\n");
    fprintf(out, "pub const ui_points = [_]u32{");
    for (int i = 0; i < NUI; i++) fprintf(out, "%s%d", i ? ", " : " ", ui_points[i]);
    fprintf(out, " };\n\n");
    fprintf(out, "pub const Range = struct { lo: u21, hi: u21, base: u16 };\n\n");
    fprintf(out, "pub const ranges = [_]Range{\n");
    int base = 0;
    for (int i = 0; i < nranges; i++) {
        fprintf(out, "    .{ .lo = 0x%04X, .hi = 0x%04X, .base = %d },\n",
                ranges[i].lo, ranges[i].hi, base);
        base += (int)(ranges[i].hi - ranges[i].lo + 1);
    }
    fprintf(out, "};\n\n");
    fprintf(out, "pub const Ligature = struct { seq: []const u8, base: u16 };\n\n");
    fprintf(out, "pub const ligatures = [_]Ligature{\n");
    for (int i = 0; i < nligatures; i++) {
        fprintf(out, "    .{ .seq = \"%s\", .base = %d },\n", ligatures[i], base);
        base += (int)strlen(ligatures[i]);
    }
    fprintf(out, "};\n");
    fclose(out);

    fprintf(stderr, "wrote src/font.dat (%ld bytes)\n", offset);
    return 0;
}
