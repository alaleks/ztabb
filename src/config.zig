//! User configuration (`~/.config/ztabb/config`) with zero-alloc parsing and
//! live reload support.
//!
//! Format is simple `key = value` lines with `#` comments:
//!   theme = dark | light
//!   font_size = 13
//!   highlight = true | false
//!   cursor = block | underline | bar
//!   cursor_blink = false | true
//!   paste_guard = true | false

const std = @import("std");
const builtin = @import("builtin");
const theme = @import("theme");
const term = @import("term");
const font = @import("font");

pub const MAX_CONFIG_BYTES = 8192;

pub const Config = struct {
    theme_kind: ?theme.Kind = null,
    font_points: ?u32 = null,
    highlight: ?bool = null,
    cursor_style: ?term.CursorStyle = null,
    cursor_blink: ?bool = null,
    paste_guard: bool = true,
    /// Content hash so live reload only applies when the file actually changed.
    hash: u64 = 0,
};

/// Resolves `$XDG_CONFIG_HOME/ztabb/config` or `~/.config/ztabb/config` into `buf`.
pub fn defaultPath(buf: *[512]u8) ?[]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) {
            return std.mem.print(buf, "{s}/ztabb/config", .{s}) catch null;
        }
    }
    const home_var: [*:0]const u8 = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = std.c.getenv(home_var) orelse return null;
    const s = std.mem.span(home);
    if (s.len == 0) return null;
    return std.mem.print(buf, "{s}/.config/ztabb/config", .{s}) catch null;
}

/// Loads and parses the user config file with zero heap allocations.
/// Returns null if the file does not exist or cannot be read.
pub fn load(io: std.Io) ?Config {
    var path_buf: [512]u8 = undefined;
    const path = defaultPath(&path_buf) orelse return null;
    return loadPath(io, path);
}

pub fn loadPath(io: std.Io, path: []const u8) ?Config {
    var text_buf: [MAX_CONFIG_BYTES]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &text_buf) catch return null;
    return parse(text);
}

/// Parses key=value configuration text without allocating.
pub fn parse(text: []const u8) Config {
    var cfg = Config{
        .hash = std.hash.Wyhash.hash(0, text),
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const no_comment = if (std.mem.indexOfScalar(u8, raw, '#')) |at| raw[0..at] else raw;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len == 0) continue;

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");
        if (key.len == 0 or val.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(key, "theme")) {
            if (std.ascii.eqlIgnoreCase(val, "dark")) cfg.theme_kind = .dark;
            if (std.ascii.eqlIgnoreCase(val, "light")) cfg.theme_kind = .light;
        } else if (std.ascii.eqlIgnoreCase(key, "font_size") or std.ascii.eqlIgnoreCase(key, "font-size")) {
            if (std.fmt.parseInt(u32, val, 10)) |pt| {
                cfg.font_points = clampFontPoints(pt);
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "highlight")) {
            if (parseBool(val)) |b| cfg.highlight = b;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor") or std.ascii.eqlIgnoreCase(key, "cursor_style")) {
            if (std.ascii.eqlIgnoreCase(val, "block")) cfg.cursor_style = .block;
            if (std.ascii.eqlIgnoreCase(val, "underline")) cfg.cursor_style = .underline;
            if (std.ascii.eqlIgnoreCase(val, "bar") or std.ascii.eqlIgnoreCase(val, "beam")) cfg.cursor_style = .bar;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor_blink") or std.ascii.eqlIgnoreCase(key, "cursor-blink")) {
            if (parseBool(val)) |b| cfg.cursor_blink = b;
        } else if (std.ascii.eqlIgnoreCase(key, "paste_guard") or std.ascii.eqlIgnoreCase(key, "paste-guard")) {
            if (parseBool(val)) |b| cfg.paste_guard = b;
        }
    }
    return cfg;
}

fn clampFontPoints(pt: u32) u32 {
    var best = font.term_points[0];
    var best_diff: u32 = if (pt >= best) pt - best else best - pt;
    for (font.term_points[1..]) |candidate| {
        const diff: u32 = if (pt >= candidate) pt - candidate else candidate - pt;
        if (diff < best_diff) {
            best = candidate;
            best_diff = diff;
        }
    }
    return best;
}

fn parseBool(val: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(val, "true") or
        std.ascii.eqlIgnoreCase(val, "yes") or
        std.ascii.eqlIgnoreCase(val, "on") or
        std.mem.eql(u8, val, "1")) return true;
    if (std.ascii.eqlIgnoreCase(val, "false") or
        std.ascii.eqlIgnoreCase(val, "no") or
        std.ascii.eqlIgnoreCase(val, "off") or
        std.mem.eql(u8, val, "0")) return false;
    return null;
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

test "parse reads valid directives, ignores comments and clamps font size" {
    const sample =
        \\# User settings
        \\theme = light
        \\font_size = 16 # comfortable on HiDPI
        \\highlight = false
        \\cursor = beam
        \\cursor_blink = true
        \\paste_guard = off
        \\unknown_key = whatever
    ;
    const cfg = parse(sample);
    try testing.expectEqual(theme.Kind.light, cfg.theme_kind.?);
    try testing.expectEqual(@as(u32, 16), cfg.font_points.?);
    try testing.expectEqual(false, cfg.highlight.?);
    try testing.expectEqual(term.CursorStyle.bar, cfg.cursor_style.?);
    try testing.expectEqual(true, cfg.cursor_blink.?);
    try testing.expectEqual(false, cfg.paste_guard);
    try testing.expect(cfg.hash != 0);
}

test "parse rejects garbage values without failing" {
    const cfg = parse("theme = neon\nfont_size = huge\ncursor = triangle\n");
    try testing.expect(cfg.theme_kind == null);
    try testing.expect(cfg.font_points == null);
    try testing.expect(cfg.cursor_style == null);
    try testing.expect(cfg.paste_guard);
}
