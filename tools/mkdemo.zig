//! Renders the README demo GIF using ztabb's real terminal emulator, layout
//! engine, syntax highlighter, themes and renderer — completely headless via an
//! SDL3 software surface, so the demo can never drift from the real app.
//!
//! Driven by `zig build demo`.

const std = @import("std");
const sdl = @import("sdl");
const rnd = @import("render");
const term = @import("term");
const theme = @import("theme");
const tabs_mod = @import("tabs");
const panes = @import("panes");
const icons = @import("icons");

const WIDTH: u32 = 960;
const HEIGHT: u32 = 460;
const TITLE_H: f32 = 32;
const TRAFFIC_INSET: f32 = 76;
const FONT_POINTS: u32 = 16;

const HostSpec = struct {
    alias: []const u8,
    detail: []const u8,
};

const ssh_hosts = [_]HostSpec{
    .{ .alias = "prod-eu-1", .detail = "deploy@10.42.0.18" },
    .{ .alias = "prod-us-2", .detail = "deploy@10.42.8.24" },
    .{ .alias = "staging-db", .detail = "ops@10.42.4.12:2222" },
    .{ .alias = "edge-cache", .detail = "admin@10.42.9.5" },
    .{ .alias = "build-arm64", .detail = "ci@192.168.1.40" },
};

const palette_items = [_]HostSpec{
    .{ .alias = "New tab", .detail = "Cmd+T" },
    .{ .alias = "Split right", .detail = "Cmd+D" },
    .{ .alias = "Split down", .detail = "Cmd+E" },
    .{ .alias = "Find in scrollback", .detail = "Cmd+F" },
    .{ .alias = "SSH connections", .detail = "Cmd+S" },
    .{ .alias = "Toggle light / dark theme", .detail = "Cmd+Y" },
    .{ .alias = "Toggle command highlighting", .detail = "Cmd+L" },
    .{ .alias = "Reload config", .detail = "" },
};

const OverlayState = union(enum) {
    none,
    search: struct {
        query: []const u8,
        wanted: ?u32 = null,
    },
    ssh_picker: struct {
        query: []const u8,
        selected: usize,
    },
    palette: struct {
        query: []const u8,
        selected: usize,
    },
};

const Demo = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    pixels: []u32,
    target: sdl.SoftwareTarget,
    renderer: rnd.Renderer,
    tabs: tabs_mod.Tabs,
    th: *const theme.Theme = &theme.dark,
    overlay: OverlayState = .none,
    toast: ?[]const u8 = null,
    frame_idx: u32 = 0,
    now_ms: u64 = 0,

    fn init(gpa: std.mem.Allocator, io: std.Io, out_dir: []const u8) !Demo {
        std.Io.Dir.cwd().deleteTree(io, out_dir) catch {};
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, out_dir, .{});
        errdefer dir.close(io);

        const pixels = try gpa.alloc(u32, WIDTH * HEIGHT);
        errdefer gpa.free(pixels);
        @memset(pixels, 0xFF212121);

        var target = try sdl.SoftwareTarget.init(pixels, @intCast(WIDTH), @intCast(HEIGHT));
        errdefer target.deinit();

        var renderer = try rnd.Renderer.init(gpa, target.renderer);
        errdefer renderer.deinit();
        renderer.setFont(FONT_POINTS, 1);

        var tabs = tabs_mod.Tabs.init(gpa);
        const bar_h = TITLE_H + @as(f32, @floatFromInt(renderer.cellH() * rnd.TAB_BAR_CELLS));
        const grid_w = @as(f32, @floatFromInt(WIDTH)) - renderer.padX() * 2;
        const grid_h = @as(f32, @floatFromInt(HEIGHT)) - bar_h - renderer.padY() * 2;
        tabs.area = .{
            .x = 0,
            .y = 0,
            .w = @max(1, @as(u32, @intFromFloat(grid_w / @as(f32, @floatFromInt(renderer.cellW()))))),
            .h = @max(1, @as(u32, @intFromFloat(grid_h / @as(f32, @floatFromInt(renderer.cellH()))))),
        };

        return .{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .pixels = pixels,
            .target = target,
            .renderer = renderer,
            .tabs = tabs,
        };
    }

    fn deinit(self: *Demo) void {
        for (self.tabs.slice()) |*tab| {
            for (&tab.slots) |*slot| {
                if (slot.*) |*p| p.terminal.deinit();
            }
        }
        self.renderer.deinit();
        self.target.deinit();
        self.gpa.free(self.pixels);
        self.dir.close(self.io);
    }

    fn addTab(self: *Demo, kind: tabs_mod.Kind, label: []const u8, osc_title: []const u8) !*tabs_mod.Tab {
        const idx = self.tabs.count;
        var tab = tabs_mod.Tab{
            .tree = panes.Tree.single(),
            .kind = kind,
            .label = @splat(0),
            .label_len = 0,
        };
        const n = @min(label.len, tabs_mod.MAX_LABEL);
        @memcpy(tab.label[0..n], label[0..n]);
        tab.label_len = n;

        var t = try term.Terminal.init(self.gpa, self.tabs.area.w, self.tabs.area.h, 256);
        errdefer t.deinit();
        if (osc_title.len > 0) {
            var osc_buf: [160]u8 = undefined;
            const osc = std.mem.print(&osc_buf, "\x1b]0;{s}\x07", .{osc_title}) catch "";
            t.write(osc);
        }
        tab.slots[0] = .{
            .pty = undefined,
            .terminal = t,
        };
        self.tabs.items[idx] = tab;
        self.tabs.count += 1;
        return &self.tabs.items[idx];
    }

    fn splitActiveRight(self: *Demo, osc_title: []const u8) !*term.Terminal {
        const tab = self.tabs.active().?;
        const new_id = try tab.tree.split(tab.focused, .horizontal, self.tabs.area);

        var rects: [panes.MAX_PANES]panes.Rect = @splat(.{});
        tab.tree.layout(self.tabs.area, &rects);

        var ids: [panes.MAX_PANES]u8 = undefined;
        for (tab.paneIds(&ids)) |id| {
            if (tab.pane(id)) |p| {
                try p.terminal.resize(rects[id].w, rects[id].h);
            }
        }

        const r = rects[new_id];
        var t = try term.Terminal.init(self.gpa, r.w, r.h, 256);
        errdefer t.deinit();
        if (osc_title.len > 0) {
            var osc_buf: [160]u8 = undefined;
            const osc = std.mem.print(&osc_buf, "\x1b]0;{s}\x07", .{osc_title}) catch "";
            t.write(osc);
        }
        tab.slots[new_id] = .{
            .pty = undefined,
            .terminal = t,
        };
        tab.focused = new_id;
        return &tab.slots[new_id].?.terminal;
    }

    fn drawTrafficLights(self: *Demo) void {
        const colors = [_]u32{ 0xFF5F56, 0xFFBD2E, 0x27C93F };
        const cy: f32 = TITLE_H / 2.0;
        const radius: f32 = 5.5;
        for (colors, 0..) |rgb, i| {
            const cx: f32 = 20.0 + @as(f32, @floatFromInt(i)) * 20.0;
            drawCircle(self.pixels, WIDTH, HEIGHT, cx, cy, radius, rgb);
        }
    }

    fn drawWindowBorder(self: *Demo) void {
        const border: u32 = 0xFF000000 | if (self.th.kind == .dark) @as(u32, 0x383838) else @as(u32, 0xC0C4CC);
        for (0..WIDTH) |x| {
            self.pixels[x] = border;
            self.pixels[(HEIGHT - 1) * WIDTH + x] = border;
        }
        for (0..HEIGHT) |y| {
            self.pixels[y * WIDTH] = border;
            self.pixels[y * WIDTH + (WIDTH - 1)] = border;
        }
    }

    fn drawDividers(self: *Demo, tab: *tabs_mod.Tab, rects: [panes.MAX_PANES]panes.Rect, top: f32) void {
        var ids: [panes.MAX_PANES]u8 = undefined;
        for (tab.paneIds(&ids)) |id| {
            const r = rects[id];
            for (tab.paneIds(&ids)) |other| {
                if (other == id) continue;
                const o = rects[other];
                if (o.x == r.x + r.w + panes.GAP and o.y < r.y + r.h and r.y < o.y + o.h) {
                    self.renderer.drawDivider(self.th, .{
                        .x = r.x + r.w,
                        .y = @max(r.y, o.y),
                        .w = panes.GAP,
                        .h = @min(r.y + r.h, o.y + o.h) - @max(r.y, o.y),
                    }, top, true);
                }
                if (o.y == r.y + r.h + panes.GAP and o.x < r.x + r.w and r.x < o.x + o.w) {
                    self.renderer.drawDivider(self.th, .{
                        .x = @max(r.x, o.x),
                        .y = r.y + r.h,
                        .w = @min(r.x + r.w, o.x + o.w) - @max(r.x, o.x),
                        .h = panes.GAP,
                    }, top, false);
                }
            }
        }
    }

    fn renderFrame(self: *Demo) !void {
        const width: f32 = @floatFromInt(WIDTH);
        const height: f32 = @floatFromInt(HEIGHT);
        const bar_h = TITLE_H + @as(f32, @floatFromInt(self.renderer.cellH() * rnd.TAB_BAR_CELLS));

        self.renderer.setThemeKind(self.th.kind);
        sdl.setRenderDrawRgb(self.renderer.r, self.th.bg);
        try sdl.renderClear(self.renderer.r);

        const active = self.tabs.active();
        self.renderer.drawTitle(
            if (active) |tab| tab.labelParts().name else "ztabb",
            if (active) |tab| (if (tab.kind == .ssh) icons.Icon.remote else icons.Icon.terminal) else .terminal,
            self.th,
            width,
            TITLE_H,
            TRAFFIC_INSET,
        );
        self.renderer.drawTabBar(&self.tabs, self.th, width, TITLE_H, self.now_ms, null);

        var active_search_summary: term.SearchSummary = .{};
        if (active) |tab| {
            var rects: [panes.MAX_PANES]panes.Rect = @splat(.{});
            tab.tree.layout(self.tabs.area, &rects);

            var ids: [panes.MAX_PANES]u8 = undefined;
            for (tab.paneIds(&ids)) |id| {
                const p = tab.pane(id) orelse continue;
                const focused = id == tab.focused;

                var text_buf: [512]u8 = undefined;
                var color_buf: [512]u32 = undefined;
                const hl = if (focused)
                    rnd.shellLineOverlay(&p.terminal, self.th, &text_buf, &color_buf)
                else
                    null;

                var search_query: []const u8 = "";
                var search_current: ?term.SearchMatch = null;
                if (focused and self.overlay == .search) {
                    search_query = self.overlay.search.query;
                    active_search_summary = p.terminal.searchQuery(search_query, self.overlay.search.wanted);
                    search_current = active_search_summary.current;
                }

                self.renderer.drawPane(
                    &p.terminal,
                    self.th,
                    rects[id],
                    bar_h,
                    hl,
                    null,
                    .{
                        .focused = focused,
                        .cursor_phase_on = true,
                        .search_query = search_query,
                        .search_current = search_current,
                    },
                );
            }
            self.drawDividers(tab, rects, bar_h);
        }

        switch (self.overlay) {
            .none => {},
            .search => |s| {
                self.renderer.drawSearchBar(s.query, active_search_summary, self.th, width, bar_h);
            },
            .ssh_picker => |s| {
                var rows_buf: [ssh_hosts.len]rnd.HostRow = undefined;
                const rows = filterRows(&ssh_hosts, s.query, &rows_buf);
                self.renderer.drawHostPicker(rows, s.selected, null, s.query, self.th, width, height);
            },
            .palette => |p| {
                var rows_buf: [palette_items.len]rnd.HostRow = undefined;
                const rows = filterRows(&palette_items, p.query, &rows_buf);
                self.renderer.drawCommandPalette(rows, p.selected, null, p.query, self.th, width, height);
            },
        }

        if (self.toast) |msg| {
            self.renderer.drawToast(msg, self.th, width, bar_h);
        }

        sdl.renderPresent(self.renderer.r);
        self.drawTrafficLights();
        self.drawWindowBorder();

        const bytes = try @import("png").encodeArgbRect(self.gpa, self.pixels, WIDTH, HEIGHT);
        defer self.gpa.free(bytes);

        var name: [32]u8 = undefined;
        const sub = try std.mem.print(&name, "frame-{d:0>4}.png", .{self.frame_idx});
        try self.dir.writeFile(self.io, .{ .sub_path = sub, .data = bytes });
        self.frame_idx += 1;
        self.now_ms += 83;
    }

    fn hold(self: *Demo, frames: usize) !void {
        for (0..frames) |_| try self.renderFrame();
    }

    fn typeText(self: *Demo, t: *term.Terminal, text: []const u8, chars_per_frame: usize) !void {
        var i: usize = 0;
        while (i < text.len) {
            const end = @min(i + chars_per_frame, text.len);
            t.write(text[i..end]);
            try self.renderFrame();
            i = end;
        }
    }
};

fn filterRows(specs: []const HostSpec, query: []const u8, out: []rnd.HostRow) []rnd.HostRow {
    var n: usize = 0;
    for (specs) |s| {
        if (query.len == 0 or containsIgnoreCase(s.alias, query) or containsIgnoreCase(s.detail, query)) {
            out[n] = .{ .alias = s.alias, .detail = s.detail };
            n += 1;
        }
    }
    return out[0..n];
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn drawCircle(pixels: []u32, w: u32, h: u32, cx: f32, cy: f32, r: f32, rgb: u32) void {
    const x0: u32 = @intFromFloat(@max(0, @floor(cx - r - 1)));
    const x1: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(w - 1)), @ceil(cx + r + 1)));
    const y0: u32 = @intFromFloat(@max(0, @floor(cy - r - 1)));
    const y1: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(h - 1)), @ceil(cy + r + 1)));

    const sr: u32 = (rgb >> 16) & 0xFF;
    const sg: u32 = (rgb >> 8) & 0xFF;
    const sb: u32 = rgb & 0xFF;

    for (y0..y1 + 1) |y| {
        for (x0..x1 + 1) |x| {
            const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            const dist = @sqrt(dx * dx + dy * dy);
            const cov = std.math.clamp(r + 0.5 - dist, 0.0, 1.0);
            if (cov <= 0) continue;
            const idx = y * w + x;
            const dst = pixels[idx];
            const dr: f32 = @floatFromInt((dst >> 16) & 0xFF);
            const dg: f32 = @floatFromInt((dst >> 8) & 0xFF);
            const db: f32 = @floatFromInt(dst & 0xFF);
            const or_: u32 = @intFromFloat(@round(dr + (@as(f32, @floatFromInt(sr)) - dr) * cov));
            const og: u32 = @intFromFloat(@round(dg + (@as(f32, @floatFromInt(sg)) - dg) * cov));
            const ob: u32 = @intFromFloat(@round(db + (@as(f32, @floatFromInt(sb)) - db) * cov));
            pixels[idx] = 0xFF000000 | (or_ << 16) | (og << 8) | ob;
        }
    }
}

const PROMPT_MAIN = "\x1b[36m~/ztabb\x1b[0m \x1b[32m\u{276F}\x1b[0m ";
const PROMPT_SSH = "\x1b[34mdeploy@prod-eu-1\x1b[0m:\x1b[36m/srv/api\x1b[0m \x1b[32m\u{276F}\x1b[0m ";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: mkdemo <out-dir>\n", .{});
        return error.MissingArgument;
    }

    var demo = try Demo.init(gpa, io, args[1]);
    defer demo.deinit();

    const tab0 = try demo.addTab(.shell, "ztabb", "~/projects/ztabb");
    const tab1 = try demo.addTab(.ssh, "prod-eu-1", "deploy@prod-eu-1:/srv/api");
    const t0 = &tab0.slots[0].?.terminal;
    const t1 = &tab1.slots[0].?.terminal;

    // Pre-populate SSH tab so switching to it looks live and multiplexed.
    t1.write(
        "\x1b[2mConnected via ControlMaster in 18 ms  (reusing ~/.ssh/.ztabb-mux)\x1b[0m\r\n\r\n" ++
            PROMPT_SSH ++ "uptime && systemctl status api --no-pager\r\n" ++
            " 09:42:11 up 47 days, 14:22,  1 user,  load average: 0.14, 0.18, 0.12\r\n" ++
            "\x1b[32m\u{25CF}\x1b[0m api.service - Edge Gateway (Zig 0.17)\r\n" ++
            "     Active: \x1b[1;32mactive (running)\x1b[0m since Mon 2026-10-16 19:20 UTC\r\n" ++
            "     Memory: \x1b[36m14.2M\x1b[0m   CPU: \x1b[36m0.3%\x1b[0m   p99: \x1b[32m1.4 ms\x1b[0m\r\n\r\n" ++
            PROMPT_SSH,
    );

    // -------------------------------------------------------------------------
    // Act 1: Live command syntax highlighting + native build & footprint card
    // -------------------------------------------------------------------------
    t0.write(PROMPT_MAIN);
    try demo.hold(4);

    try demo.typeText(t0, "zig build -Doptimize=ReleaseFast", 2);
    try demo.hold(6);

    // Every line below is <= 43 columns so the box stays razor-sharp even
    // after splitting the tab in half (46 cols per pane).
    t0.write(
        "\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m Built in \x1b[1m0.42s\x1b[0m -> \x1b[36mzig-out/bin/ztabb\x1b[0m\r\n\r\n" ++
            "\x1b[2m\u{250C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{252C}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2510}\x1b[0m\r\n" ++
            "\x1b[2m\u{2502}\x1b[0m \x1b[1mProcess  \x1b[0m \x1b[2m\u{2502}\x1b[0m \x1b[32m1 native Zig binary\x1b[0m         \x1b[2m\u{2502}\x1b[0m\r\n" ++
            "\x1b[2m\u{2502}\x1b[0m \x1b[1mIdle CPU \x1b[0m \x1b[2m\u{2502}\x1b[0m \x1b[32m~0%\x1b[0m  (redraws on change)    \x1b[2m\u{2502}\x1b[0m\r\n" ++
            "\x1b[2m\u{2502}\x1b[0m \x1b[1mMemory   \x1b[0m \x1b[2m\u{2502}\x1b[0m \x1b[36m~23 MB\x1b[0m own \u{00B7} \x1b[36m63 KB\x1b[0m / tab    \x1b[2m\u{2502}\x1b[0m\r\n" ++
            "\x1b[2m\u{2502}\x1b[0m \x1b[1mOn disk  \x1b[0m \x1b[2m\u{2502}\x1b[0m \x1b[36m~30 MB\x1b[0m  (no Electron)       \x1b[2m\u{2502}\x1b[0m\r\n" ++
            "\x1b[2m\u{2502}\x1b[0m \x1b[1mHot path \x1b[0m \x1b[2m\u{2502}\x1b[0m \x1b[33m0 allocs\x1b[0m \u{00B7} SIMD ASCII       \x1b[2m\u{2502}\x1b[0m\r\n" ++
            "\x1b[2m\u{2514}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2534}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2518}\x1b[0m\r\n\r\n" ++
            PROMPT_MAIN,
    );
    try demo.hold(16);

    // -------------------------------------------------------------------------
    // Act 2: Split right (Cmd+D) + unfocused dim + tests + background badge
    // -------------------------------------------------------------------------
    const t_right = try demo.splitActiveRight("~/projects/ztabb");
    t_right.write(PROMPT_MAIN);
    demo.toast = "Split right   Cmd+D";
    try demo.hold(6);

    try demo.typeText(t_right, "zig build test", 2);
    demo.toast = null;
    try demo.hold(3);

    t_right.write(
        "\r\n" ++
            "\x1b[2mRunning 18 unit test suites...\x1b[0m\r\n\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m panes      re-wrap on resize\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m terminal   SIMD ASCII fast path\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m render     0-alloc 3-pass batch\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m ssh        ControlMaster mux\r\n" ++
            "\x1b[32m\u{2713}\x1b[0m theme      WCAG contrast checks\r\n" ++
            "\r\n" ++
            "\x1b[1;32mAll 18 suites passed\x1b[0m \x1b[2min 0.19s\x1b[0m\r\n\r\n" ++
            PROMPT_MAIN,
    );
    tab1.bell = true;
    try demo.hold(14);

    // -------------------------------------------------------------------------
    // Act 3: Incremental scrollback search (Cmd+F)
    // -------------------------------------------------------------------------
    demo.overlay = .{ .search = .{ .query = "" } };
    try demo.hold(3);

    const search_word = "SIMD";
    for (1..search_word.len + 1) |k| {
        demo.overlay = .{ .search = .{ .query = search_word[0..k] } };
        try demo.hold(2);
    }
    try demo.hold(12);
    demo.overlay = .none;

    // -------------------------------------------------------------------------
    // Act 4: One-keystroke SSH launcher (Cmd+S) -> multiplexed host tab
    // -------------------------------------------------------------------------
    demo.overlay = .{ .ssh_picker = .{ .query = "", .selected = 0 } };
    try demo.hold(7);

    const ssh_query = "prod";
    for (1..ssh_query.len + 1) |k| {
        demo.overlay = .{ .ssh_picker = .{ .query = ssh_query[0..k], .selected = 0 } };
        try demo.hold(2);
    }
    demo.overlay = .{ .ssh_picker = .{ .query = ssh_query, .selected = 1 } };
    try demo.hold(4);
    demo.overlay = .{ .ssh_picker = .{ .query = ssh_query, .selected = 0 } };
    try demo.hold(5);

    demo.overlay = .none;
    demo.tabs.active_idx = 1;
    tab1.bell = false;
    tab1.activity = false;
    try demo.hold(15);

    // -------------------------------------------------------------------------
    // Act 5: Command Palette (Cmd+P) -> Live Light Theme recolor (Cmd+Y)
    // -------------------------------------------------------------------------
    demo.tabs.active_idx = 0;
    t_right.write("rg --color=auto \"fast\" src/ ");
    try demo.hold(4);

    demo.overlay = .{ .palette = .{ .query = "", .selected = 5 } };
    try demo.hold(6);

    const pal_query = "light";
    for (1..pal_query.len + 1) |k| {
        demo.overlay = .{ .palette = .{ .query = pal_query[0..k], .selected = 0 } };
        try demo.hold(2);
    }
    try demo.hold(5);

    demo.overlay = .none;
    demo.th = &theme.light;
    demo.toast = "Theme: gerry light   Cmd+Y";
    try demo.hold(10);
    demo.toast = null;
    try demo.hold(16);
}
