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

/// Default window size in points on first launch, matching Tabby's roomy
/// default so side-by-side splits fit comfortably from the start.
pub const DEFAULT_WINDOW_W: i32 = 1200;
pub const DEFAULT_WINDOW_H: i32 = 720;
pub const MIN_WINDOW_W: i32 = 320;
pub const MIN_WINDOW_H: i32 = 240;
pub const MAX_WINDOW_W: i32 = 8192;
pub const MAX_WINDOW_H: i32 = 8192;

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
    window_width: ?i32 = null,
    window_height: ?i32 = null,
    remember_window: bool = true,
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

/// Persisted window geometry restored across launches.
pub const WindowState = struct {
    width: i32 = DEFAULT_WINDOW_W,
    height: i32 = DEFAULT_WINDOW_H,
    x: ?i32 = null,
    y: ?i32 = null,
    maximized: bool = false,
};

pub const DisplayBounds = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

/// Resolves the directory `$XDG_CONFIG_HOME/ztabb` or `~/.config/ztabb`.
pub fn configDirPath(buf: *[512]u8) ?[]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const s = std.mem.span(xdg);
        if (s.len > 0) {
            return std.mem.print(buf, "{s}/ztabb", .{s}) catch null;
        }
    }
    const home_var: [*:0]const u8 = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = std.c.getenv(home_var) orelse return null;
    const s = std.mem.span(home);
    if (s.len == 0) return null;
    return std.mem.print(buf, "{s}/.config/ztabb", .{s}) catch null;
}

/// Resolves `$XDG_CONFIG_HOME/ztabb/config` or `~/.config/ztabb/config` into `buf`.
pub fn defaultPath(buf: *[512]u8) ?[]const u8 {
    var dir_buf: [512]u8 = undefined;
    const dir = configDirPath(&dir_buf) orelse return null;
    return std.mem.print(buf, "{s}/config", .{dir}) catch null;
}

/// Resolves `$XDG_CONFIG_HOME/ztabb/window` or `~/.config/ztabb/window` into `buf`.
pub fn windowStatePath(buf: *[512]u8) ?[]const u8 {
    var dir_buf: [512]u8 = undefined;
    const dir = configDirPath(&dir_buf) orelse return null;
    return std.mem.print(buf, "{s}/window", .{dir}) catch null;
}

/// Loads saved window geometry, returning null if absent or unreadable.
pub fn loadWindowState(io: std.Io) ?WindowState {
    var path_buf: [512]u8 = undefined;
    const path = windowStatePath(&path_buf) orelse return null;
    var text_buf: [512]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &text_buf) catch return null;
    return parseWindowState(text);
}

/// Persists window geometry to `$XDG_CONFIG_HOME/ztabb/window` (best-effort).
pub fn saveWindowState(io: std.Io, state: WindowState) void {
    var dir_buf: [512]u8 = undefined;
    const dir_path = configDirPath(&dir_buf) orelse return;
    var dir = std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{}) catch return;
    defer dir.close(io);

    var out_buf: [256]u8 = undefined;
    const content = formatWindowState(state, &out_buf);
    dir.writeFile(io, .{ .sub_path = "window", .data = content }) catch {};
}

pub fn parseWindowState(text: []const u8) ?WindowState {
    var state = WindowState{};
    var got_size = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const leading = std.mem.trimStart(u8, raw, " \t\r");
        if (leading.len == 0 or leading[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, leading, '=') orelse continue;
        const key = std.mem.trim(u8, leading[0..eq], " \t");
        const val = stripValueComment(leading[eq + 1 ..]);
        if (key.len == 0 or val.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(key, "width")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                state.width = std.math.clamp(v, MIN_WINDOW_W, MAX_WINDOW_W);
                got_size = true;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "height")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| {
                state.height = std.math.clamp(v, MIN_WINDOW_H, MAX_WINDOW_H);
                got_size = true;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "x")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| state.x = v else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "y")) {
            if (std.fmt.parseInt(i32, val, 10)) |v| state.y = v else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "maximized")) {
            if (parseBool(val)) |b| state.maximized = b;
        }
    }
    return if (got_size) state else null;
}

pub fn formatWindowState(state: WindowState, buf: *[256]u8) []const u8 {
    const w = std.math.clamp(state.width, MIN_WINDOW_W, MAX_WINDOW_W);
    const h = std.math.clamp(state.height, MIN_WINDOW_H, MAX_WINDOW_H);
    const max_str: []const u8 = if (state.maximized) "true" else "false";
    if (state.x != null and state.y != null) {
        return std.mem.print(
            buf,
            "width = {d}\nheight = {d}\nx = {d}\ny = {d}\nmaximized = {s}\n",
            .{ w, h, state.x.?, state.y.?, max_str },
        ) catch "";
    }
    return std.mem.print(
        buf,
        "width = {d}\nheight = {d}\nmaximized = {s}\n",
        .{ w, h, max_str },
    ) catch "";
}

/// Ensures a restored window stays visible and sized within a currently
/// connected display (e.g. after unplugging an external monitor).
pub fn fitWindowToDisplays(state: WindowState, displays: []const DisplayBounds) WindowState {
    var out = state;
    out.width = std.math.clamp(out.width, MIN_WINDOW_W, MAX_WINDOW_W);
    out.height = std.math.clamp(out.height, MIN_WINDOW_H, MAX_WINDOW_H);
    if (displays.len == 0) return out;

    var target: ?DisplayBounds = null;
    if (out.x != null and out.y != null) {
        const wx: i64 = out.x.?;
        const wy: i64 = out.y.?;
        // A saved position is valid when its title-bar centre lands on a display.
        const probe_x = wx + @divTrunc(@as(i64, out.width), 2);
        const probe_y = wy + 16;
        for (displays) |d| {
            const dx: i64 = d.x;
            const dy: i64 = d.y;
            const dw: i64 = d.w;
            const dh: i64 = d.h;
            if (probe_x >= dx and probe_x < dx + dw and
                probe_y >= dy and probe_y < dy + dh)
            {
                target = d;
                break;
            }
        }
        if (target == null) {
            // Monitor was disconnected: let the OS centre on the primary display.
            out.x = null;
            out.y = null;
        }
    }

    const d = target orelse displays[0];
    if (d.w > 0) out.width = @min(out.width, @max(MIN_WINDOW_W, d.w));
    if (d.h > 0) out.height = @min(out.height, @max(MIN_WINDOW_H, d.h));
    if (out.x != null and out.y != null) {
        const dx: i64 = d.x;
        const dy: i64 = d.y;
        const max_x = dx + @max(0, @as(i64, d.w) - out.width);
        const max_y = dy + @max(0, @as(i64, d.h) - out.height);
        const cx = std.math.clamp(@as(i64, out.x.?), dx, max_x);
        const cy = std.math.clamp(@as(i64, out.y.?), dy, max_y);
        out.x = @intCast(std.math.clamp(cx, std.math.minInt(i32), std.math.maxInt(i32)));
        out.y = @intCast(std.math.clamp(cy, std.math.minInt(i32), std.math.maxInt(i32)));
    }
    return out;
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
        } else if (std.ascii.eqlIgnoreCase(key, "window_width") or std.ascii.eqlIgnoreCase(key, "window-width")) {
            if (std.fmt.parseInt(i32, val, 10)) |w| {
                cfg.window_width = std.math.clamp(w, MIN_WINDOW_W, MAX_WINDOW_W);
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "window_height") or std.ascii.eqlIgnoreCase(key, "window-height")) {
            if (std.fmt.parseInt(i32, val, 10)) |h| {
                cfg.window_height = std.math.clamp(h, MIN_WINDOW_H, MAX_WINDOW_H);
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "remember_window") or std.ascii.eqlIgnoreCase(key, "remember-window")) {
            if (parseBool(val)) |b| cfg.remember_window = b;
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
    try testing.expect(cfg.remember_window);
}

test "window state round-trips and clamps against connected displays" {
    const original = WindowState{
        .width = 1320,
        .height = 840,
        .x = 120,
        .y = 60,
        .maximized = true,
    };
    var buf: [256]u8 = undefined;
    const text = formatWindowState(original, &buf);
    const parsed = parseWindowState(text).?;
    try testing.expectEqual(original.width, parsed.width);
    try testing.expectEqual(original.height, parsed.height);
    try testing.expectEqual(original.x, parsed.x);
    try testing.expectEqual(original.y, parsed.y);
    try testing.expectEqual(original.maximized, parsed.maximized);

    const displays = [_]DisplayBounds{
        .{ .x = 0, .y = 25, .w = 1512, .h = 910 },
    };
    const fitted = fitWindowToDisplays(parsed, &displays);
    try testing.expectEqual(@as(i32, 1320), fitted.width);
    try testing.expectEqual(@as(i32, 840), fitted.height);
    try testing.expectEqual(@as(?i32, 120), fitted.x);
    try testing.expectEqual(@as(?i32, 60), fitted.y);

    // A position from a disconnected external monitor clears x/y and clamps size.
    const offscreen = WindowState{ .width = 2400, .height = 1400, .x = 3200, .y = 100 };
    const rescued = fitWindowToDisplays(offscreen, &displays);
    try testing.expect(rescued.x == null and rescued.y == null);
    try testing.expectEqual(@as(i32, 1512), rescued.width);
    try testing.expectEqual(@as(i32, 910), rescued.height);
}

test "window state with extreme saved coordinates does not overflow" {
    const displays = [_]DisplayBounds{
        .{ .x = 0, .y = 25, .w = 1512, .h = 910 },
    };
    const from_text = parseWindowState(
        "width = 1200\nheight = 720\nx = 2147483647\ny = -2147483648\nmaximized = false\n",
    ).?;
    const fitted = fitWindowToDisplays(from_text, &displays);
    try testing.expect(fitted.x == null and fitted.y == null);

    const extreme_displays = [_]DisplayBounds{
        .{ .x = std.math.maxInt(i32) - 500, .y = std.math.maxInt(i32) - 500, .w = 1512, .h = 910 },
    };
    const near_edge = WindowState{
        .width = 1200,
        .height = 720,
        .x = std.math.maxInt(i32) - 10,
        .y = std.math.maxInt(i32) - 10,
    };
    const clamped = fitWindowToDisplays(near_edge, &extreme_displays);
    try testing.expect(clamped.x != null and clamped.x.? >= extreme_displays[0].x);
    try testing.expect(clamped.y != null and clamped.y.? >= extreme_displays[0].y);
}

test "parse reads window_width, window_height, and remember_window" {
    const cfg = parse("window_width = 1400\nwindow_height = 850\nremember_window = false\n");
    try testing.expectEqual(@as(i32, 1400), cfg.window_width.?);
    try testing.expectEqual(@as(i32, 850), cfg.window_height.?);
    try testing.expectEqual(false, cfg.remember_window);
}
