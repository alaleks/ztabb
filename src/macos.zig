//! macOS window integration.
//!
//! Lets the window's content run the full height of the frame and hides the
//! system's own title text, so ztabb can set the title in its own face and
//! colours. The frame itself, its buttons and every behaviour attached to them
//! stay exactly as the platform draws them: this changes what the title bar
//! *shows*, not what it *is*.
//!
//! On any other platform every call here is a no-op and the window keeps its
//! ordinary title.

const std = @import("std");
const builtin = @import("builtin");

pub const enabled = builtin.os.tag == .macos;

const objc = struct {
    const Id = ?*anyopaque;
    const Sel = ?*anyopaque;

    extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
    extern "c" fn objc_getClass(name: [*:0]const u8) Id;
    extern "c" fn objc_msgSend() void;

    /// objc_msgSend has no single signature: on arm64 it must be called
    /// through a pointer typed for the exact arguments, not as a variadic.
    fn msg(comptime Fn: type) *const Fn {
        return @ptrCast(&objc_msgSend);
    }

    fn sel(comptime name: [:0]const u8) Sel {
        return sel_registerName(name.ptr);
    }

    fn class(comptime name: [:0]const u8) Id {
        return objc_getClass(name.ptr);
    }
};

const CGFloat = f64;
const CGPoint = extern struct { x: CGFloat, y: CGFloat };
const CGSize = extern struct { width: CGFloat, height: CGFloat };
const CGRect = extern struct { origin: CGPoint, size: CGSize };

/// `NSWindowStyleMaskFullSizeContentView`.
const FULL_SIZE_CONTENT_VIEW: u64 = 1 << 15;
/// `NSWindowTitleVisibilityHidden`.
const TITLE_HIDDEN: i64 = 1;

/// Turns the title bar into a transparent strip over the content.
///
/// Returns the height of that strip in window points, which is the inset the
/// caller must leave clear at the top; zero when there is nothing to do.
pub fn useTransparentTitlebar(nswindow: ?*anyopaque) f32 {
    if (!enabled) return 0;
    const window = nswindow orelse return 0;

    const setBool = objc.msg(fn (objc.Id, objc.Sel, bool) callconv(.c) void);
    const setI64 = objc.msg(fn (objc.Id, objc.Sel, i64) callconv(.c) void);
    const setU64 = objc.msg(fn (objc.Id, objc.Sel, u64) callconv(.c) void);
    const getU64 = objc.msg(fn (objc.Id, objc.Sel) callconv(.c) u64);

    // Let the content view run behind the title bar, then take the title text
    // away and make the bar itself transparent. The buttons are untouched.
    const mask = getU64(window, objc.sel("styleMask"));
    setU64(window, objc.sel("setStyleMask:"), mask | FULL_SIZE_CONTENT_VIEW);
    setBool(window, objc.sel("setTitlebarAppearsTransparent:"), true);
    setI64(window, objc.sel("setTitleVisibility:"), TITLE_HIDDEN);

    return titlebarHeight(window);
}

/// The height of the title bar in window points: the part of the frame the
/// content now runs behind, and which the buttons sit in.
fn titlebarHeight(window: objc.Id) f32 {
    const getRect = objc.msg(fn (objc.Id, objc.Sel) callconv(.c) CGRect);
    const frame = getRect(window, objc.sel("frame"));
    const content = getRect(window, objc.sel("contentLayoutRect"));
    const height = frame.size.height - content.size.height;
    // A sane fallback if the window is mid-transition and reports nothing
    // useful: 28pt is the standard bar.
    if (height <= 0 or height > 200) return 28;
    return @floatCast(height);
}

/// Takes Cmd+W back from the menu bar and gives it to the application.
///
/// SDL installs the standard macOS menu bar, whose Window menu carries a Close
/// item bound to Cmd+W. Cocoa offers every key press to the menu before the
/// window sees it, so that item quietly swallowed the shortcut ztabb binds to
/// closing a pane: the whole window shut instead, taking every other pane and
/// tab with it.
///
/// Only the shortcut is removed, not the item: the Window menu still offers
/// Close, and the frame's own close button is untouched. Cmd+Shift+W is left
/// alone -- ztabb binds nothing to it, so there is nothing to take back.
pub fn releaseCloseShortcut() void {
    if (!enabled) return;

    const getId = objc.msg(fn (objc.Id, objc.Sel) callconv(.c) objc.Id);
    const getCount = objc.msg(fn (objc.Id, objc.Sel) callconv(.c) i64);
    const itemAt = objc.msg(fn (objc.Id, objc.Sel, i64) callconv(.c) objc.Id);
    const getSel = objc.msg(fn (objc.Id, objc.Sel) callconv(.c) objc.Sel);
    const setId = objc.msg(fn (objc.Id, objc.Sel, objc.Id) callconv(.c) void);
    const fromUtf8 = objc.msg(fn (objc.Id, objc.Sel, [*:0]const u8) callconv(.c) objc.Id);

    const app = getId(objc.class("NSApplication"), objc.sel("sharedApplication"));
    const menu = getId(app, objc.sel("mainMenu")) orelse return;
    const empty = fromUtf8(objc.class("NSString"), objc.sel("stringWithUTF8String:"), "");
    // The item is identified by what it does rather than by its title, which
    // is localised, or by its position, which SDL is free to change.
    const performClose = objc.sel("performClose:");

    var i: i64 = 0;
    const tops = getCount(menu, objc.sel("numberOfItems"));
    while (i < tops) : (i += 1) {
        const sub = getId(itemAt(menu, objc.sel("itemAtIndex:"), i), objc.sel("submenu")) orelse continue;
        var j: i64 = 0;
        const items = getCount(sub, objc.sel("numberOfItems"));
        while (j < items) : (j += 1) {
            const item = itemAt(sub, objc.sel("itemAtIndex:"), j) orelse continue;
            if (getSel(item, objc.sel("action")) != performClose) continue;
            setId(item, objc.sel("setKeyEquivalent:"), empty);
        }
    }
}

/// Where the window's own buttons end, in points, so a title drawn in the bar
/// starts clear of them.
pub fn trafficLightsWidth() f32 {
    if (!enabled) return 0;
    // Three buttons on a 20pt pitch from a 20pt inset.
    return 78;
}

// -- native CoreText color emoji & fallback glyph rasterizer ---------------

pub const RasterKind = enum { none, color, mono };

const ct = if (enabled) struct {
    const CFTypeRef = ?*anyopaque;
    const CFStringRef = ?*anyopaque;
    const CTFontRef = ?*anyopaque;
    const CGColorSpaceRef = ?*anyopaque;
    const CGContextRef = ?*anyopaque;
    const CFIndex = isize;
    const CFRange = extern struct { location: CFIndex, length: CFIndex };
    const UniChar = u16;
    const CGGlyph = u16;
    const kCFStringEncodingUTF8: u32 = 0x08000100;
    const kCTFontOrientationHorizontal: u32 = 1;
    const kCTFontTraitColorGlyphs: u32 = 1 << 13;
    const kCGImageAlphaPremultipliedFirst: u32 = 2;
    const kCGBitmapByteOrder32Host: u32 = 2 << 12;

    extern "c" fn CFRelease(cf: CFTypeRef) void;
    extern "c" fn CFStringCreateWithCString(alloc: CFTypeRef, cstr: [*:0]const u8, enc: u32) CFStringRef;
    extern "c" fn CFStringCreateWithCharacters(alloc: CFTypeRef, chars: [*]const UniChar, num: CFIndex) CFStringRef;
    extern "c" fn CFStringCompare(s1: CFStringRef, s2: CFStringRef, opts: usize) CFIndex;
    extern "c" fn CTFontCreateWithName(name: CFStringRef, size: CGFloat, matrix: ?*const anyopaque) CTFontRef;
    extern "c" fn CTFontCreateForString(font: CTFontRef, str: CFStringRef, range: CFRange) CTFontRef;
    extern "c" fn CTFontCopyPostScriptName(font: CTFontRef) CFStringRef;
    extern "c" fn CTFontGetSymbolicTraits(font: CTFontRef) u32;
    extern "c" fn CTFontGetGlyphsForCharacters(font: CTFontRef, chars: [*]const UniChar, glyphs: [*]CGGlyph, count: CFIndex) bool;
    extern "c" fn CTFontGetBoundingRectsForGlyphs(font: CTFontRef, orient: u32, glyphs: [*]const CGGlyph, rects: ?*CGRect, count: CFIndex) CGRect;
    extern "c" fn CTFontDrawGlyphs(font: CTFontRef, glyphs: [*]const CGGlyph, positions: [*]const CGPoint, count: usize, ctx: CGContextRef) void;
    extern "c" fn CGColorSpaceCreateWithName(name: CFStringRef) CGColorSpaceRef;
    extern "c" fn CGColorSpaceRelease(cs: CGColorSpaceRef) void;
    extern "c" fn CGBitmapContextCreate(data: ?*anyopaque, w: usize, h: usize, bpc: usize, bpr: usize, cs: CGColorSpaceRef, info: u32) CGContextRef;
    extern "c" fn CGContextRelease(ctx: CGContextRef) void;
    extern "c" fn CGContextSetRGBFillColor(ctx: CGContextRef, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) void;
    extern "c" fn CGContextFillRect(ctx: CGContextRef, rect: CGRect) void;
    extern "c" fn CGContextSetShouldAntialias(ctx: CGContextRef, should: bool) void;
    extern "c" fn CGContextSetAllowsFontSmoothing(ctx: CGContextRef, allows: bool) void;
    extern "c" fn CGContextSetShouldSmoothFonts(ctx: CGContextRef, should: bool) void;
    extern "c" fn CGContextSetAllowsFontSubpixelPositioning(ctx: CGContextRef, allows: bool) void;
    extern "c" fn CGContextSetShouldSubpixelPositionFonts(ctx: CGContextRef, should: bool) void;
    extern "c" fn CGContextTranslateCTM(ctx: CGContextRef, tx: CGFloat, ty: CGFloat) void;
    extern "c" fn CGContextScaleCTM(ctx: CGContextRef, sx: CGFloat, sy: CGFloat) void;
    extern "c" const kCGColorSpaceSRGB: CFStringRef;
} else struct {};

const light_gamma_lut: [256]u8 = blk: {
    var lut: [256]u8 = undefined;
    for (0..256) |i| {
        const a = @as(f64, @floatFromInt(i)) / 255.0;
        const v = a * @sqrt(@sqrt(a)) * 255.0 + 0.5;
        lut[i] = @intFromFloat(std.math.clamp(v, 0.0, 255.0));
    }
    break :blk lut;
};

/// Maximum pixels supported in a single wide/color glyph rasterization (e.g. 64x64).
pub const MAX_RASTER_PIXELS: usize = 64 * 64;

/// Rasterizes a color emoji or fallback Unicode glyph via CoreText into `out`
/// (`w * h` straight-alpha ARGB8888 pixels). On non-macOS returns `.none`.
pub fn rasterizeGlyph(
    cp: u21,
    w: u32,
    h: u32,
    font_px: f32,
    prefer_color: bool,
    light: bool,
    out: []u32,
) RasterKind {
    if (!enabled) return .none;
    const pixels = @as(usize, w) * h;
    if (w == 0 or h == 0 or pixels > out.len or pixels > MAX_RASTER_PIXELS) return .none;

    var chars: [2]ct.UniChar = .{ 0, 0 };
    var nchars: ct.CFIndex = 1;
    if (cp < 0x10000) {
        chars[0] = @intCast(cp);
    } else {
        const v = cp - 0x10000;
        chars[0] = @intCast(0xD800 + (v >> 10));
        chars[1] = @intCast(0xDC00 + (v & 0x3FF));
        nchars = 2;
    }

    var glyphs: [2]ct.CGGlyph = .{ 0, 0 };
    var use_font: ct.CTFontRef = null;
    var is_color = false;

    // 1. Try Apple Color Emoji first when caller prefers color emoji (wide
    //    emoji cells or emoji blocks).
    if (prefer_color or cp >= 0x1F000) {
        const ename = ct.CFStringCreateWithCString(null, "AppleColorEmoji", ct.kCFStringEncodingUTF8);
        if (ename != null) {
            defer ct.CFRelease(ename);
            const ef = ct.CTFontCreateWithName(ename, @floatCast(font_px), null);
            if (ef != null) {
                if (ct.CTFontGetGlyphsForCharacters(ef, &chars, &glyphs, nchars) and glyphs[0] != 0) {
                    use_font = ef;
                    is_color = true;
                } else {
                    ct.CFRelease(ef);
                }
            }
        }
    }

    // 2. Otherwise ask CoreText's cascade for whichever installed face covers `cp`.
    if (use_font == null) {
        const bname = ct.CFStringCreateWithCString(null, "Menlo-Regular", ct.kCFStringEncodingUTF8) orelse return .none;
        defer ct.CFRelease(bname);
        const base = ct.CTFontCreateWithName(bname, @floatCast(font_px), null) orelse return .none;
        defer ct.CFRelease(base);
        const cf_str = ct.CFStringCreateWithCharacters(null, &chars, nchars) orelse return .none;
        defer ct.CFRelease(cf_str);
        const found = ct.CTFontCreateForString(base, cf_str, .{ .location = 0, .length = nchars }) orelse return .none;

        const ps = ct.CTFontCopyPostScriptName(found);
        const lr = ct.CFStringCreateWithCString(null, "LastResort", ct.kCFStringEncodingUTF8);
        const is_last_resort = ps != null and lr != null and ct.CFStringCompare(ps, lr, 0) == 0;
        if (ps != null) ct.CFRelease(ps);
        if (lr != null) ct.CFRelease(lr);

        if (is_last_resort or !ct.CTFontGetGlyphsForCharacters(found, &chars, &glyphs, nchars) or glyphs[0] == 0) {
            ct.CFRelease(found);
            return .none;
        }
        use_font = found;
        is_color = (ct.CTFontGetSymbolicTraits(found) & ct.kCTFontTraitColorGlyphs) != 0;
    }
    defer ct.CFRelease(use_font);

    const bounds = ct.CTFontGetBoundingRectsForGlyphs(
        use_font,
        ct.kCTFontOrientationHorizontal,
        &glyphs,
        null,
        1,
    );
    if (bounds.size.width <= 0 or bounds.size.height <= 0) return .none;

    var raw: [MAX_RASTER_PIXELS * 4]u8 = undefined;
    const raw_slice = raw[0 .. pixels * 4];
    @memset(raw_slice, 0);

    const cs = ct.CGColorSpaceCreateWithName(ct.kCGColorSpaceSRGB) orelse return .none;
    defer ct.CGColorSpaceRelease(cs);
    const ctx = ct.CGBitmapContextCreate(
        raw_slice.ptr,
        w,
        h,
        8,
        @as(usize, w) * 4,
        cs,
        ct.kCGImageAlphaPremultipliedFirst | ct.kCGBitmapByteOrder32Host,
    ) orelse return .none;
    defer ct.CGContextRelease(ctx);

    const fw: CGFloat = @floatFromInt(w);
    const fh: CGFloat = @floatFromInt(h);
    const margin: CGFloat = if (is_color) 0.90 else 0.88;
    const sx = fw * margin / bounds.size.width;
    const sy = fh * margin / bounds.size.height;
    const scale = @min(sx, sy);
    const dx = (fw - bounds.size.width * scale) / 2.0 - bounds.origin.x * scale;
    const dy = (fh - bounds.size.height * scale) / 2.0 - bounds.origin.y * scale;

    if (!is_color) {
        ct.CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
        ct.CGContextFillRect(ctx, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = fw, .height = fh } });
        ct.CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    }
    ct.CGContextSetShouldAntialias(ctx, true);
    ct.CGContextSetAllowsFontSmoothing(ctx, !is_color);
    ct.CGContextSetShouldSmoothFonts(ctx, !is_color);
    ct.CGContextSetAllowsFontSubpixelPositioning(ctx, true);
    ct.CGContextSetShouldSubpixelPositionFonts(ctx, true);

    ct.CGContextTranslateCTM(ctx, dx, dy);
    ct.CGContextScaleCTM(ctx, scale, scale);
    const pos = CGPoint{ .x = 0.0, .y = 0.0 };
    ct.CTFontDrawGlyphs(use_font, &glyphs, @ptrCast(&pos), 1, ctx);

    var any = false;
    if (is_color) {
        for (0..pixels) |i| {
            const b: u32 = raw_slice[i * 4 + 0];
            const g: u32 = raw_slice[i * 4 + 1];
            const r: u32 = raw_slice[i * 4 + 2];
            const a: u32 = raw_slice[i * 4 + 3];
            if (a == 0) {
                out[i] = 0;
                continue;
            }
            any = true;
            // Convert premultiplied BGRA from CoreGraphics to straight ARGB8888 for SDL_BLENDMODE_BLEND.
            const sr: u32 = @min(255, (r * 255 + a / 2) / a);
            const sg: u32 = @min(255, (g * 255 + a / 2) / a);
            const sb: u32 = @min(255, (b * 255 + a / 2) / a);
            out[i] = (a << 24) | (sr << 16) | (sg << 8) | sb;
        }
        return if (any) .color else .none;
    }

    for (0..pixels) |i| {
        const b: u32 = raw_slice[i * 4 + 0];
        const g: u32 = raw_slice[i * 4 + 1];
        const r: u32 = raw_slice[i * 4 + 2];
        const luma: u8 = @intCast((r * 77 + g * 150 + b * 29 + 128) >> 8);
        const a: u8 = if (light) light_gamma_lut[luma] else luma;
        if (a != 0) any = true;
        out[i] = (@as(u32, a) << 24) | 0x00FFFFFF;
    }
    return if (any) .mono else .none;
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

test "every call is inert off macOS" {
    if (enabled) return;
    try testing.expectEqual(@as(f32, 0), useTransparentTitlebar(null));
    try testing.expectEqual(@as(f32, 0), trafficLightsWidth());
    releaseCloseShortcut();
}

test "releasing the close shortcut is safe with no menu bar yet" {
    // Called before SDL has an application object on macOS, and on every other
    // platform where there is no menu bar at all.
    releaseCloseShortcut();
}

test "a null window is handled rather than dereferenced" {
    // SDL hands back null when the platform has no Cocoa window to give.
    try testing.expectEqual(@as(f32, 0), useTransparentTitlebar(null));
}

test "the buttons leave room for a title beside them" {
    if (!enabled) return;
    try testing.expect(trafficLightsWidth() > 60);
    try testing.expect(trafficLightsWidth() < 140);
}

test "native CoreText rasterizes full-color emoji and monochrome CJK fallback" {
    if (!enabled) return;
    var buf: [34 * 37]u32 = undefined;
    // 🚀 renders as full-color Apple Color Emoji with non-greyscale RGB channels.
    try testing.expectEqual(RasterKind.color, rasterizeGlyph(0x1F680, 34, 37, 28, true, false, &buf));
    var colored: usize = 0;
    for (buf) |px| {
        const a = (px >> 24) & 0xff;
        const r = (px >> 16) & 0xff;
        const g = (px >> 8) & 0xff;
        const b = px & 0xff;
        if (a > 64 and (r != g or g != b)) colored += 1;
    }
    try testing.expect(colored > 20);

    // ✅ also renders in full color.
    try testing.expectEqual(RasterKind.color, rasterizeGlyph(0x2705, 34, 37, 28, true, false, &buf));

    // CJK ideograph renders cleanly via CoreText fallback as monochrome alpha.
    try testing.expectEqual(RasterKind.mono, rasterizeGlyph(0x4E2D, 34, 37, 28, false, false, &buf));
}
