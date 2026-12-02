//! User configuration (`~/.config/ztabb/config`) with zero-alloc parsing,
//! custom theme colours, custom key bindings, and live reload support.
//!
//! Format is simple `key = value` lines with `#` comments:
//!   theme = dark | light
//!   bg = #1e1e2e
//!   fg = #cdd6f4
//!   cursor = #f5e0dc
//!   selection = #45475a
//!   ansi.0 = #45475a ... ansi.15 = #a6adc8
//!   font_size = 14
//!   highlight = true | false
//!   cursor_style = block | underline | bar
//!   cursor_blink = false | true
//!   paste_guard = true | false
//!   bind.split_right = d
//!   bind.command_palette = p

const std = @import("std");
const builtin = @import("builtin");
const theme = @import("theme");
const term = @import("term");
const font = @import("font");

pub const MAX_CONFIG_BYTES = 16384;
pub const MAX_BINDINGS = 32;

pub const BindAction = enum(u8) {
    new_tab,
    close_pane,
    ssh_picker,
    command_palette,
    find,
    paste,
    copy_line,
    prev_tab,
    next_tab,
    split_right,
    split_down,
    zoom_pane,
    equalize_panes,
    resize_left,
    resize_right,
    resize_up,
    resize_down,
    focus_left,
    focus_right,
    focus_up,
    focus_down,
    prev_prompt,
    next_prompt,
    zoom_in,
    zoom_out,
    zoom_reset,
    toggle_theme,
    toggle_highlight,
    clear_scrollback,
    reload_config,
};

pub const BindKey = union(enum) {
    none,
    char: u8,
    enter,
    up,
    down,
    left,
    right,
    pageup,
    pagedown,
    home,
    end,
};

pub const KeyBinding = struct {
    action: BindAction,
    key: BindKey,
};

pub const ThemeOverrides = struct {
    bg: ?u32 = null,
    fg: ?u32 = null,
    cursor: ?u32 = null,
    cursor_text: ?u32 = null,
    selection: ?u32 = null,
    tab_bar_bg: ?u32 = null,
    tab_active_bg: ?u32 = null,
    tab_inactive_bg: ?u32 = null,
    tab_active_fg: ?u32 = null,
    tab_inactive_fg: ?u32 = null,
    tab_border: ?u32 = null,
    ansi: [16]?u32 = @splat(null),

    pub fn any(self: *const ThemeOverrides) bool {
        if (self.bg != null or self.fg != null or self.cursor != null or
            self.cursor_text != null or self.selection != null or
            self.tab_bar_bg != null or self.tab_active_bg != null or
            self.tab_inactive_bg != null or self.tab_active_fg != null or
            self.tab_inactive_fg != null or self.tab_border != null) return true;
        for (self.ansi) |c| {
            if (c != null) return true;
        }
        return false;
    }

    /// Layers user colour overrides on top of `base`, deriving matching tab
    /// chrome when `bg`/`fg` are customised without explicit chrome colours.
    pub fn apply(self: *const ThemeOverrides, base: theme.Theme) theme.Theme {
        var out = base;
        if (!self.any()) return out;
        out.name = "custom";

        if (self.bg) |bg| {
            out.bg = bg;
            out.tab_active_bg = bg;
            out.cursor_text = bg;
            const chrome_mix: u32 = if (base.kind == .dark) 0x000000 else 0xFFFFFF;
            out.tab_bar_bg = theme.mix(bg, chrome_mix, 0.72);
            out.tab_inactive_bg = theme.mix(bg, chrome_mix, 0.85);
            out.tab_border = theme.mix(bg, chrome_mix, 0.60);
        }
        if (self.fg) |fg| {
            out.fg = fg;
            out.cursor = fg;
            out.tab_active_fg = fg;
            out.tab_inactive_fg = theme.mix(fg, out.bg, 0.62);
            out.hl_unknown = fg;
        }
        if (self.cursor) |c| out.cursor = c;
        if (self.cursor_text) |c| out.cursor_text = c;
        if (self.selection) |c| out.selection = c;
        if (self.tab_bar_bg) |c| out.tab_bar_bg = c;
        if (self.tab_active_bg) |c| out.tab_active_bg = c;
        if (self.tab_inactive_bg) |c| out.tab_inactive_bg = c;
        if (self.tab_active_fg) |c| out.tab_active_fg = c;
        if (self.tab_inactive_fg) |c| out.tab_inactive_fg = c;
        if (self.tab_border) |c| out.tab_border = c;
        for (self.ansi, 0..) |opt, i| {
            if (opt) |c| out.ansi[i] = c;
        }
        return out;
    }
};

pub const Config = struct {
    theme_kind: ?theme.Kind = null,
    colors: ThemeOverrides = .{},
    font_points: ?u32 = null,
    highlight: ?bool = null,
    cursor_style: ?term.CursorStyle = null,
    cursor_blink: ?bool = null,
    paste_guard: bool = true,
    bindings: [MAX_BINDINGS]KeyBinding = undefined,
    binding_count: usize = 0,
    /// Content hash so live reload only applies when the file actually changed.
    hash: u64 = 0,

    pub fn bindingSlice(self: *const Config) []const KeyBinding {
        return self.bindings[0..self.binding_count];
    }

    fn setBinding(self: *Config, action: BindAction, key: BindKey) void {
        for (self.bindings[0..self.binding_count]) |*b| {
            if (b.action == action) {
                b.key = key;
                return;
            }
        }
        if (self.binding_count < MAX_BINDINGS) {
            self.bindings[self.binding_count] = .{ .action = action, .key = key };
            self.binding_count += 1;
        }
    }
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

/// Strips inline comments (` # ...`) without eating hex colours like `#1e1e2e`.
fn stripValueComment(raw: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    for (trimmed, 0..) |ch, i| {
        if (i > 0 and ch == '#' and (trimmed[i - 1] == ' ' or trimmed[i - 1] == '\t')) {
            return std.mem.trim(u8, trimmed[0..i], " \t\r\"'");
        }
    }
    return std.mem.trim(u8, trimmed, " \t\r\"'");
}

/// Parses key=value configuration text without allocating.
pub fn parse(text: []const u8) Config {
    var cfg = Config{
        .hash = std.hash.Wyhash.hash(0, text),
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const leading = std.mem.trimStart(u8, raw, " \t\r");
        if (leading.len == 0 or leading[0] == '#') continue;

        const eq = std.mem.indexOfScalar(u8, leading, '=') orelse continue;
        const key = std.mem.trim(u8, leading[0..eq], " \t");
        const val = stripValueComment(leading[eq + 1 ..]);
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
        } else if (std.ascii.eqlIgnoreCase(key, "cursor_style") or std.ascii.eqlIgnoreCase(key, "cursor-style")) {
            if (parseCursorStyle(val)) |cs| cfg.cursor_style = cs;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor")) {
            // `cursor` accepts either a shape (`block`/`underline`/`bar`) or a hex colour (`#rrggbb`).
            if (parseCursorStyle(val)) |cs| {
                cfg.cursor_style = cs;
            } else if (parseHexColor(val)) |rgb| {
                cfg.colors.cursor = rgb;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "cursor_blink") or std.ascii.eqlIgnoreCase(key, "cursor-blink")) {
            if (parseBool(val)) |b| cfg.cursor_blink = b;
        } else if (std.ascii.eqlIgnoreCase(key, "paste_guard") or std.ascii.eqlIgnoreCase(key, "paste-guard")) {
            if (parseBool(val)) |b| cfg.paste_guard = b;
        } else if (parseColorKey(&cfg.colors, key, val)) {
            continue;
        } else if (startsWithIgnoreCase(key, "bind.") or startsWithIgnoreCase(key, "bind_")) {
            const action_name = key[5..];
            if (parseAction(action_name)) |act| {
                if (parseBindKey(val)) |bk| {
                    cfg.setBinding(act, bk);
                }
            }
        }
    }
    return cfg;
}

fn parseColorKey(colors: *ThemeOverrides, key: []const u8, val: []const u8) bool {
    const rgb = parseHexColor(val) orelse return false;
    if (std.ascii.eqlIgnoreCase(key, "bg") or std.ascii.eqlIgnoreCase(key, "background")) {
        colors.bg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "fg") or std.ascii.eqlIgnoreCase(key, "foreground")) {
        colors.fg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "cursor_color") or std.ascii.eqlIgnoreCase(key, "cursor-color")) {
        colors.cursor = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "cursor_text") or std.ascii.eqlIgnoreCase(key, "cursor-text")) {
        colors.cursor_text = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "selection") or std.ascii.eqlIgnoreCase(key, "selection_bg")) {
        colors.selection = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_bar_bg")) {
        colors.tab_bar_bg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_active_bg")) {
        colors.tab_active_bg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_inactive_bg")) {
        colors.tab_inactive_bg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_active_fg")) {
        colors.tab_active_fg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_inactive_fg")) {
        colors.tab_inactive_fg = rgb;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(key, "tab_border")) {
        colors.tab_border = rgb;
        return true;
    }
    if (startsWithIgnoreCase(key, "ansi.") or startsWithIgnoreCase(key, "ansi_")) {
        const idx = std.fmt.parseInt(u8, key[5..], 10) catch return false;
        if (idx < 16) {
            colors.ansi[idx] = rgb;
            return true;
        }
    }
    return false;
}

pub fn parseHexColor(val: []const u8) ?u32 {
    const hex = if (std.mem.startsWith(u8, val, "#"))
        val[1..]
    else if (startsWithIgnoreCase(val, "0x"))
        val[2..]
    else
        val;
    if (hex.len != 6) return null;
    return std.fmt.parseInt(u32, hex, 16) catch null;
}

fn parseCursorStyle(val: []const u8) ?term.CursorStyle {
    if (std.ascii.eqlIgnoreCase(val, "block")) return .block;
    if (std.ascii.eqlIgnoreCase(val, "underline")) return .underline;
    if (std.ascii.eqlIgnoreCase(val, "bar") or std.ascii.eqlIgnoreCase(val, "beam")) return .bar;
    return null;
}

fn parseAction(name: []const u8) ?BindAction {
    const Map = struct { k: []const u8, a: BindAction };
    const table = [_]Map{
        .{ .k = "new_tab", .a = .new_tab },
        .{ .k = "close_pane", .a = .close_pane },
        .{ .k = "close_tab", .a = .close_pane },
        .{ .k = "ssh_picker", .a = .ssh_picker },
        .{ .k = "ssh", .a = .ssh_picker },
        .{ .k = "command_palette", .a = .command_palette },
        .{ .k = "palette", .a = .command_palette },
        .{ .k = "find", .a = .find },
        .{ .k = "search", .a = .find },
        .{ .k = "paste", .a = .paste },
        .{ .k = "copy", .a = .copy_line },
        .{ .k = "prev_tab", .a = .prev_tab },
        .{ .k = "next_tab", .a = .next_tab },
        .{ .k = "split_right", .a = .split_right },
        .{ .k = "split_down", .a = .split_down },
        .{ .k = "zoom_pane", .a = .zoom_pane },
        .{ .k = "maximize_pane", .a = .zoom_pane },
        .{ .k = "equalize_panes", .a = .equalize_panes },
        .{ .k = "equalize", .a = .equalize_panes },
        .{ .k = "resize_left", .a = .resize_left },
        .{ .k = "resize_right", .a = .resize_right },
        .{ .k = "resize_up", .a = .resize_up },
        .{ .k = "resize_down", .a = .resize_down },
        .{ .k = "focus_left", .a = .focus_left },
        .{ .k = "focus_right", .a = .focus_right },
        .{ .k = "focus_up", .a = .focus_up },
        .{ .k = "focus_down", .a = .focus_down },
        .{ .k = "prev_prompt", .a = .prev_prompt },
        .{ .k = "next_prompt", .a = .next_prompt },
        .{ .k = "zoom_in", .a = .zoom_in },
        .{ .k = "zoom_out", .a = .zoom_out },
        .{ .k = "zoom_reset", .a = .zoom_reset },
        .{ .k = "toggle_theme", .a = .toggle_theme },
        .{ .k = "toggle_highlight", .a = .toggle_highlight },
        .{ .k = "clear_scrollback", .a = .clear_scrollback },
        .{ .k = "reload_config", .a = .reload_config },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry.k)) return entry.a;
    }
    return null;
}

pub fn parseBindKey(val: []const u8) ?BindKey {
    var s = val;
    // Allow optional `cmd+` or `ctrl+shift+` prefix so both `f` and `cmd+f` work.
    if (startsWithIgnoreCase(s, "cmd+")) {
        s = s[4..];
    } else if (startsWithIgnoreCase(s, "ctrl+shift+")) {
        s = s[11..];
    }
    if (s.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "unbound")) return .none;
    if (std.ascii.eqlIgnoreCase(s, "enter") or std.ascii.eqlIgnoreCase(s, "return")) return .enter;
    if (std.ascii.eqlIgnoreCase(s, "up")) return .up;
    if (std.ascii.eqlIgnoreCase(s, "down")) return .down;
    if (std.ascii.eqlIgnoreCase(s, "left")) return .left;
    if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
    if (std.ascii.eqlIgnoreCase(s, "pageup") or std.ascii.eqlIgnoreCase(s, "pgup")) return .pageup;
    if (std.ascii.eqlIgnoreCase(s, "pagedown") or std.ascii.eqlIgnoreCase(s, "pgdn")) return .pagedown;
    if (std.ascii.eqlIgnoreCase(s, "home")) return .home;
    if (std.ascii.eqlIgnoreCase(s, "end")) return .end;
    if (s.len == 1 and s[0] >= 0x21 and s[0] <= 0x7E) {
        return .{ .char = std.ascii.toLower(s[0]) };
    }
    return null;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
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

test "parse reads valid directives, hex theme colours and key bindings" {
    const sample =
        \\# User settings
        \\theme = dark
        \\bg = #1e1e2e # catppuccin mocha base
        \\fg = #cdd6f4
        \\cursor_color = #f5e0dc
        \\selection = #45475a
        \\ansi.1 = #f38ba8
        \\ansi_4 = #89b4fa
        \\font_size = 16 # comfortable on HiDPI
        \\highlight = false
        \\cursor = beam
        \\cursor_blink = true
        \\paste_guard = off
        \\bind.split_right = cmd+v
        \\bind.clear_scrollback = k
        \\bind.ssh_picker = none
        \\unknown_key = whatever
    ;
    const cfg = parse(sample);
    try testing.expectEqual(theme.Kind.dark, cfg.theme_kind.?);
    try testing.expectEqual(@as(u32, 0x1e1e2e), cfg.colors.bg.?);
    try testing.expectEqual(@as(u32, 0xcdd6f4), cfg.colors.fg.?);
    try testing.expectEqual(@as(u32, 0xf5e0dc), cfg.colors.cursor.?);
    try testing.expectEqual(@as(u32, 0x45475a), cfg.colors.selection.?);
    try testing.expectEqual(@as(u32, 0xf38ba8), cfg.colors.ansi[1].?);
    try testing.expectEqual(@as(u32, 0x89b4fa), cfg.colors.ansi[4].?);
    try testing.expectEqual(@as(u32, 16), cfg.font_points.?);
    try testing.expectEqual(false, cfg.highlight.?);
    try testing.expectEqual(term.CursorStyle.bar, cfg.cursor_style.?);
    try testing.expectEqual(true, cfg.cursor_blink.?);
    try testing.expectEqual(false, cfg.paste_guard);
    try testing.expectEqual(@as(usize, 3), cfg.binding_count);
    try testing.expectEqual(BindAction.split_right, cfg.bindings[0].action);
    try testing.expectEqual(BindKey{ .char = 'v' }, cfg.bindings[0].key);
    try testing.expectEqual(BindAction.clear_scrollback, cfg.bindings[1].action);
    try testing.expectEqual(BindKey{ .char = 'k' }, cfg.bindings[1].key);
    try testing.expectEqual(BindAction.ssh_picker, cfg.bindings[2].action);
    try testing.expectEqual(BindKey.none, cfg.bindings[2].key);

    const resolved = cfg.colors.apply(theme.dark);
    try testing.expectEqualStrings("custom", resolved.name);
    try testing.expectEqual(@as(u32, 0x1e1e2e), resolved.bg);
    try testing.expectEqual(@as(u32, 0x1e1e2e), resolved.tab_active_bg);
    try testing.expectEqual(@as(u32, 0xf38ba8), resolved.ansi[1]);
    try testing.expectEqual(theme.dark.ansi[2], resolved.ansi[2]);
}

test "parse rejects garbage values without failing" {
    const cfg = parse("theme = neon\nfont_size = huge\ncursor = triangle\nbg = #12\nbind.nope = x\n");
    try testing.expect(cfg.theme_kind == null);
    try testing.expect(!cfg.colors.any());
    try testing.expect(cfg.font_points == null);
    try testing.expect(cfg.cursor_style == null);
    try testing.expectEqual(@as(usize, 0), cfg.binding_count);
    try testing.expect(cfg.paste_guard);
}
