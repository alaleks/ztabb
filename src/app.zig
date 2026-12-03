//! Window, event loop and key bindings.

const std = @import("std");
const sdl = @import("sdl");
const tabs_mod = @import("tabs");
const term = @import("term");
const theme = @import("theme");
const ssh = @import("ssh");
const rnd = @import("render");
const panes = @import("panes");
const appicon = @import("appicon");
const macos = @import("macos");
const font = @import("font");
const config = @import("config");

const log = std.log.scoped(.ztabb);

const TOAST_MS: u64 = 2200;

/// How long to block waiting for the next event, given how long the window has
/// been quiet.
///
/// pty output is not an SDL event, so the loop has to come back and poll for
/// it; the wait is the ceiling on how late that output can appear. Holding it
/// at one frame forever costs ~60 wakeups a second in a window that is just
/// sitting at a prompt, so it backs off while keeping new output responsive.
pub const IdlePacer = struct {
    /// Milliseconds of quiet before each step. Kept <= 16ms so SSH output
    /// arriving from idle still lands within one 60Hz frame.
    const SNAPPY_MS: i32 = 2;
    const FRAME_MS: i32 = 8;
    const RELAXED_MS: i32 = 12;
    const IDLE_MS: i32 = 16;

    quiet_since: u64 = 0,

    pub fn activity(self: *IdlePacer, now: u64) void {
        self.quiet_since = now;
    }

    pub fn waitMs(self: *const IdlePacer, now: u64) i32 {
        const quiet = now -| self.quiet_since;
        // Just after a keystroke, poll hard: this is the window in which the
        // shell echoes and the user is watching for it.
        if (quiet < 120) return SNAPPY_MS;
        if (quiet < 600) return FRAME_MS;
        if (quiet < 3000) return RELAXED_MS;
        return IDLE_MS;
    }
};

test "idle pty poll timeout stays within a 60Hz frame" {
    var pacer = IdlePacer{};
    pacer.activity(100);
    try std.testing.expectEqual(@as(i32, 2), pacer.waitMs(100));
    try std.testing.expectEqual(@as(i32, 8), pacer.waitMs(300));
    try std.testing.expectEqual(@as(i32, 12), pacer.waitMs(800));
    try std.testing.expectEqual(@as(i32, 16), pacer.waitMs(3200));
}

pub const App = struct {
    gpa: std.mem.Allocator,
    /// Owned here so the whole app shares one I/O backend.
    io_backend: *std.Io.Threaded,
    window: *sdl.Window,
    renderer: rnd.Renderer,
    tabs: tabs_mod.Tabs,
    hosts: ssh.Config,

    theme_kind: theme.Kind,
    active_theme: theme.Theme = theme.dark,
    theme_overrides: config.ThemeOverrides = .{},
    config_theme_kind: ?theme.Kind = null,
    highlight_enabled: bool = true,
    paste_guard_enabled: bool = true,
    remember_window: bool = true,
    window_state: config.WindowState = .{},
    window_state_dirty: bool = false,
    window_state_dirty_ms: u64 = 0,
    default_cursor_style: term.CursorStyle = .block,
    default_cursor_blink: bool = false,
    bindings: [config.MAX_BINDINGS]config.KeyBinding = undefined,
    binding_count: usize = 0,
    config_hash: u64 = 0,
    config_checked_ms: u64 = 0,
    /// The transparent title strip: its height in window points as the
    /// platform reports it, and in backbuffer pixels for drawing.
    title_points: f32 = 0,
    title_h: f32 = 0,
    /// Terminal font size in points; the interface follows it a step down.
    font_points: u32 = font.default_points,
    /// Pixels per point, as the window reports it. Fractional on the
    /// desktops that allow it, so kept as one.
    density: f32 = 1,

    win_w: i32 = 0,
    win_h: i32 = 0,
    cols: u32 = 80,
    rows: u32 = 24,

    running: bool = true,
    text_gate: TextGate = .{},
    /// Physical key press waiting for its paired `TEXT_INPUT` event so Kitty
    /// Keyboard Protocol flags 4 (alternate keys) and 16 (associated text)
    /// carry both the base key and the OS-translated text.
    pending_key: ?PendingKey = null,
    /// Something outside the terminal grid changed and the window must be
    /// redrawn even though no pty produced output.
    ui_dirty: bool = true,
    /// Guards `onWindowEvent` against drawing inside its own draw.
    in_window_event: bool = false,
    /// The title last handed to SDL, so it is not reset every frame.
    title_buf: [tabs_mod.MAX_LABEL + 16:0]u8 = @splat(0),

    pacer: IdlePacer = .{},
    /// The last presented frame, used to coalesce bursts of terminal output.
    last_frame_ms: ?u64 = null,
    /// Set during `pumpEvents` only when bytes were actually written to a pty,
    /// so `awaitEcho` never blocks the loop on mouse motion or key-up events.
    pty_wrote: bool = false,
    /// Fractional trackpad scroll accumulator so slow gestures never drop.
    wheel_accum: f32 = 0,
    /// When the active pane first entered DECSET 2026 synchronized output.
    sync_since_ms: ?u64 = null,
    /// Blink phase for DECSCUSR blinking cursors; stays solid while typing.
    cursor_blink_on: bool = true,
    cursor_blink_ms: u64 = 0,
    /// The range the mouse is drawing, or has drawn, over the terminal.
    selection: ?term.Selection = null,
    dragging: bool = false,
    tab_drag: ?usize = null,
    /// The cell the program was last told the pointer was in, so motion is
    /// reported once per cell crossed rather than once per pixel moved.
    last_motion_cell: ?struct { col: u32, row: u32 } = null,
    /// Where a press went to the program instead of starting a selection. A
    /// drag that follows one is almost always someone trying to select.
    swallowed_press: ?struct { x: f32, y: f32 } = null,
    /// How to select while a program holds the mouse is worth saying once.
    hinted_shift_select: bool = false,
    /// Where the pointer was last seen, so a drag held beyond the edge of the
    /// grid keeps scrolling while it is not moving.
    drag_y: f32 = 0,
    /// The tab the pointer is resting on, whose name scrolls while it is too
    /// long to sit still.
    hover_tab: ?usize = null,
    /// Branch node of the split divider currently hovered or being dragged.
    hover_divider: ?u8 = null,
    divider_drag: ?DividerDrag = null,
    cursor_default: ?*sdl.Cursor = null,
    cursor_text: ?*sdl.Cursor = null,
    cursor_ew: ?*sdl.Cursor = null,
    cursor_ns: ?*sdl.Cursor = null,
    cursor_pointer: ?*sdl.Cursor = null,
    active_cursor: sdl.SystemCursor = .default,
    menu: ?MenuState = null,
    picker: ?Picker = null,
    picker_rows: [ssh.MAX_HOSTS]rnd.HostRow = undefined,
    picker_details: [ssh.MAX_HOSTS][128]u8 = undefined,
    picker_host_indices: [ssh.MAX_HOSTS]usize = undefined,
    search: ?SearchState = null,
    /// Pending confirmation for a multiline paste outside bracketed-paste mode.
    paste_confirm_until: u64 = 0,
    paste_confirm_hash: u64 = 0,
    toast: ?Toast = null,

    const DividerDrag = struct {
        node: u8,
        dir: panes.Dir,
    };

    const SearchState = struct {
        query: [term.MAX_SEARCH_QUERY]u8 = undefined,
        query_len: usize = 0,
        wanted_idx: ?u32 = null,
        summary: term.SearchSummary = .{},

        fn queryText(self: *const SearchState) []const u8 {
            return self.query[0..self.query_len];
        }
    };

    /// The host list (or command palette) is bounded, so it lives in the app
    /// rather than being allocated and freed every time the modal opens.
    const PickerMode = enum { ssh, palette };

    const Picker = struct {
        mode: PickerMode = .ssh,
        selected: usize = 0,
        hovered: ?usize = null,
        count: usize = 0,
        query: [64]u8 = undefined,
        query_len: usize = 0,

        fn queryText(self: *const Picker) []const u8 {
            return self.query[0..self.query_len];
        }
    };

    const PaletteEntry = struct {
        name: []const u8,
        shortcut: []const u8,
        action: Action,
    };

    const palette_entries = [_]PaletteEntry{
        .{ .name = "New tab", .shortcut = "Cmd+T", .action = .new_tab },
        .{ .name = "Split right", .shortcut = "Cmd+D", .action = .split_right },
        .{ .name = "Split down", .shortcut = "Cmd+E", .action = .split_down },
        .{ .name = "Zoom / unzoom pane", .shortcut = "Cmd+Enter", .action = .zoom_pane },
        .{ .name = "Equalize panes", .shortcut = "", .action = .equalize_panes },
        .{ .name = "Close pane", .shortcut = "Cmd+W", .action = .close_pane },
        .{ .name = "Find in scrollback", .shortcut = "Cmd+F", .action = .find },
        .{ .name = "SSH connections", .shortcut = "Cmd+S", .action = .ssh_picker },
        .{ .name = "Toggle light / dark theme", .shortcut = "Cmd+Y", .action = .toggle_theme },
        .{ .name = "Toggle command highlighting", .shortcut = "Cmd+L", .action = .toggle_highlight },
        .{ .name = "Zoom in", .shortcut = "Cmd+=", .action = .zoom_in },
        .{ .name = "Zoom out", .shortcut = "Cmd+-", .action = .zoom_out },
        .{ .name = "Reset zoom", .shortcut = "Cmd+0", .action = .zoom_reset },
        .{ .name = "Previous prompt (OSC 133)", .shortcut = "Cmd+PgUp", .action = .prev_prompt },
        .{ .name = "Next prompt (OSC 133)", .shortcut = "Cmd+PgDn", .action = .next_prompt },
        .{ .name = "Clear scrollback", .shortcut = "", .action = .clear_scrollback },
        .{ .name = "Reload config", .shortcut = "", .action = .reload_config },
    };

    /// What the right-button menu offers. Ordered as the menu draws them.
    const MenuItem = enum {
        copy,
        paste,
        split_right,
        split_down,
        zoom_pane,
        equalize_panes,
        close_pane,
        close_tab,
        close_left,
        close_right,
        close_all,
    };

    const menu_labels = [_][]const u8{
        "Copy",
        "Paste",
        "Split right",
        "Split down",
        "Zoom pane",
        "Equalize panes",
        "Close pane",
        "Close tab",
        "Close tabs to left",
        "Close tabs to right",
        "Close all tabs",
    };
    const tab_menu_start = @backingInt(MenuItem.close_tab);
    /// The longest label, in cells, which is what sets the menu's width.
    const menu_cells: u32 = 19;
    const pane_menu_cells: u32 = 14;

    const MenuState = struct {
        x: f32,
        y: f32,
        hovered: ?usize = null,
        tabs: bool = false,

        fn start(self: MenuState) usize {
            return if (self.tabs) tab_menu_start else 0;
        }

        fn end(self: MenuState) usize {
            return if (self.tabs) menu_labels.len else tab_menu_start;
        }
    };

    const Toast = struct {
        buf: [96]u8,
        len: usize,
        until: u64,
    };

    pub fn init(gpa: std.mem.Allocator) !App {
        const io_backend = try gpa.create(std.Io.Threaded);
        errdefer gpa.destroy(io_backend);
        io_backend.* = .init(gpa, .{});
        errdefer io_backend.deinit();

        try sdl.init();
        errdefer sdl.quit();

        const loaded_cfg = config.load(io_backend.io());
        const initial_window = resolveInitialWindowState(io_backend.io(), loaded_cfg);

        const window = try sdl.createWindow("ztabb", initial_window.width, initial_window.height);
        errdefer sdl.destroyWindow(window);
        if (initial_window.x != null and initial_window.y != null) {
            sdl.setWindowPosition(window, initial_window.x.?, initial_window.y.?);
        }
        if (initial_window.maximized) {
            sdl.maximizeWindow(window);
        }

        const sdl_renderer = try sdl.createRenderer(window);
        errdefer sdl.destroyRenderer(sdl_renderer);
        // Without vsync the loop spins as fast as the GPU allows, which is
        // what made the first version peg a core while sitting idle.
        sdl.setVSync(sdl_renderer, true);

        var renderer = try rnd.Renderer.init(gpa, sdl_renderer);
        errdefer renderer.deinit();

        setAppIcon(gpa, window);
        // The frame, its buttons and their behaviour stay the platform's; only
        // the title text moves under ztabb's control.
        const title_points = macos.useTransparentTitlebar(sdl.getNativeWindow(window));
        // Cmd+W belongs to the pane, not to the window frame; SDL's menu bar
        // claims it by default.
        macos.releaseCloseShortcut();
        sdl.startTextInput(window);

        // A missing or unreadable ~/.ssh/config is normal, not an error.
        var hosts = ssh.load(gpa, io_backend.io()) catch ssh.Config{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .hosts = &.{},
        };
        errdefer hosts.deinit();

        var app = App{
            .gpa = gpa,
            .io_backend = io_backend,
            .window = window,
            .renderer = renderer,
            .tabs = tabs_mod.Tabs.init(gpa),
            .hosts = hosts,
            .theme_kind = theme.fromEnv(),
        };
        app.title_points = title_points;
        app.window_state = initial_window;
        app.cursor_default = sdl.createSystemCursor(.default);
        app.cursor_text = sdl.createSystemCursor(.text);
        app.cursor_ew = sdl.createSystemCursor(.ew_resize);
        app.cursor_ns = sdl.createSystemCursor(.ns_resize);
        app.cursor_pointer = sdl.createSystemCursor(.pointer);
        app.rebuildTheme();
        if (loaded_cfg) |cfg| {
            app.applyConfig(cfg, false);
        }
        app.measure();
        _ = try app.tabs.addShell(app.cols, app.rows);
        app.applyCursorDefaults();
        return app;
    }

    /// Draws the app icon and hands it to the window manager. 512px is the
    /// largest size macOS asks for in the Dock; it downsamples from there.
    fn setAppIcon(gpa: std.mem.Allocator, window: *sdl.Window) void {
        const size: u32 = 512;
        const pixels = gpa.alloc(u32, size * size) catch return;
        defer gpa.free(pixels);
        appicon.render(size, pixels);
        sdl.setWindowIcon(window, pixels, @intCast(size));
    }

    pub fn deinit(self: *App) void {
        if (self.remember_window) {
            self.recordWindowGeometry();
            config.saveWindowState(self.io_backend.io(), self.window_state);
        }
        self.tabs.deinit();
        self.hosts.deinit();
        if (self.cursor_pointer) |c| sdl.destroyCursor(c);
        if (self.cursor_ns) |c| sdl.destroyCursor(c);
        if (self.cursor_ew) |c| sdl.destroyCursor(c);
        if (self.cursor_text) |c| sdl.destroyCursor(c);
        if (self.cursor_default) |c| sdl.destroyCursor(c);
        const r = self.renderer.r;
        self.renderer.deinit();
        sdl.stopTextInput(self.window);
        sdl.destroyRenderer(r);
        sdl.destroyWindow(self.window);
        sdl.quit();
        self.io_backend.deinit();
        self.gpa.destroy(self.io_backend);
    }

    fn th(self: *const App) *const theme.Theme {
        return &self.active_theme;
    }

    fn rebuildTheme(self: *App) void {
        const base = theme.byKind(self.theme_kind).*;
        if (self.theme_overrides.any() and
            (self.config_theme_kind == null or self.config_theme_kind.? == self.theme_kind))
        {
            self.active_theme = self.theme_overrides.apply(base);
        } else {
            self.active_theme = base;
        }
    }

    /// Recomputes the pixel grid and the resulting character grid.
    fn measure(self: *App) void {
        var px_w: i32 = 0;
        var px_h: i32 = 0;
        sdl.getRenderOutputSize(self.renderer.r, &px_w, &px_h);
        if (px_w <= 0 or px_h <= 0) sdl.getWindowSize(self.window, &px_w, &px_h);

        // Asked for, not derived from the backbuffer over the window size.
        // Those are two separately-updated numbers: on WINDOW_RESIZED the
        // size in points has already changed while the backbuffer still
        // reports the old one, and a grid measured from that mismatched pair
        // fits neither -- a whole frame laid out at the wrong cell count,
        // once for every step of a drag.
        self.density = sdl.getWindowPixelDensity(self.window);

        self.win_w = px_w;
        self.win_h = px_h;
        self.renderer.setFont(self.font_points, atlasScaleFor(self.density));

        const cw: i32 = @intCast(self.renderer.cellW());
        const ch: i32 = @intCast(self.renderer.cellH());
        // The content now runs behind the title bar, so that strip has to be
        // left clear of the grid.
        self.title_h = @round(self.title_points * self.density);
        const chrome = ch * @as(i32, @intCast(rnd.TAB_BAR_CELLS)) + @as(i32, @intFromFloat(self.title_h));
        // The grid is inset, so the padding comes out of the space it gets.
        const pad_x = @as(i32, @intFromFloat(self.renderer.padX())) * 2;
        const pad_y = @as(i32, @intFromFloat(self.renderer.padY())) * 2;
        self.cols = @intCast(@max(1, @divTrunc(px_w - pad_x, cw)));
        self.rows = @intCast(@max(1, @divTrunc(px_h - chrome - pad_y, ch)));
    }

    /// Which baked glyph set a display of this density wants.
    ///
    /// Rounded, and never below 1: a fractional density has no set of its own,
    /// and the nearer of the two reads better than the smaller of them.
    /// Written to survive a nonsense answer, NaN included.
    fn atlasScaleFor(density: f32) u32 {
        if (!(density > 1)) return 1;
        return @intFromFloat(@min(@round(density), 8));
    }

    /// Re-measures, and re-lays the tabs only if that changed anything.
    ///
    /// Resizing a window produces two events, and the first of them carries a
    /// backbuffer that has not caught up yet. Returning early when nothing
    /// moved keeps that one from re-laying the grid and raising a SIGWINCH for
    /// a size the shell already has -- which it answers by repainting its
    /// prompt, once for every step of a drag.
    ///
    /// It says nothing about whether to draw. The caller decides that, and
    /// during a resize the answer is always yes.
    fn applyGeometry(self: *App) void {
        const was_w = self.win_w;
        const was_h = self.win_h;
        const was_cols = self.cols;
        const was_rows = self.rows;
        const was_density = self.density;

        self.measure();

        if (self.win_w == was_w and self.win_h == was_h and
            self.cols == was_cols and self.rows == was_rows and
            self.density == was_density) return;

        self.tabs.resizeAll(self.cols, self.rows);
        self.ui_dirty = true;
    }

    /// How long to wait for the shell to echo a keystroke before drawing the
    /// frame. Shorter for SSH where RTT is network-bound.
    const ECHO_WAIT_LOCAL_MS: i32 = 5;
    const ECHO_WAIT_SSH_MS: i32 = 2;
    /// Maximum hold while a TUI holds DECSET 2026 (Synchronized Output) open.
    const SYNC_HOLD_MS: u64 = 16;
    /// Coalescing interval for pure-output bursts (~120Hz capable displays).
    const OUTPUT_FRAME_MS: u64 = 8;

    /// Redraws while the desktop holds the event loop hostage.
    ///
    /// macOS runs its own modal loop for the whole of a window drag, and
    /// neither `pollEvent` nor `waitEventTimeout` returns until it ends: the
    /// window is frozen for the drag and the compositor stretches whatever
    /// frame it had, so the text visibly grows and snaps back. This watch is
    /// called from inside that loop, where a frame can still be drawn.
    ///
    /// The event is left in the queue, so the ordinary path handles it again
    /// once the drag finishes. Both passes are idempotent.
    fn onWindowEvent(userdata: ?*anyopaque, event: *sdl.Event) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(userdata orelse return true));
        switch (event.type_) {
            sdl.EVENT_WINDOW_EXPOSED,
            sdl.EVENT_WINDOW_RESIZED,
            sdl.EVENT_WINDOW_PIXEL_SIZE_CHANGED,
            => {
                // Drawing posts events of its own on some backends; one level
                // is all this needs.
                if (self.in_window_event) return true;
                self.in_window_event = true;
                defer self.in_window_event = false;
                // Every one of these means the frame on screen no longer
                // matches the window: the platform has already resized the
                // drawable, so a frame that is not redrawn leaves stale pixels
                // in the strip that just appeared. RESIZED in particular
                // arrives before the backbuffer has caught up, so the geometry
                // usually measures unchanged there -- and reading that as
                // "nothing to draw" is what left the artefacts behind while a
                // window was being dragged larger.
                self.ui_dirty = true;
                self.applyGeometry();
                self.render();
            },
            else => {},
        }
        return true;
    }

    pub fn run(self: *App) void {
        // Installed here rather than in `init`: this is the first point at
        // which the app is at the address it will keep.
        sdl.addEventWatch(onWindowEvent, self);
        defer sdl.removeEventWatch(onWindowEvent, self);

        while (self.running) {
            self.pty_wrote = false;
            const had_input = self.pumpEvents();
            // Only wait for an echo when we actually wrote to the pty — never
            // on mouse motion, key-up, or window events.
            if (self.pty_wrote) {
                const is_ssh = if (self.tabs.active()) |tab| tab.kind == .ssh else false;
                self.tabs.awaitEcho(if (is_ssh) ECHO_WAIT_SSH_MS else ECHO_WAIT_LOCAL_MS);
            }
            const had_output = self.tabs.pumpAll();
            if (had_output) self.takeClipboards();
            if (self.tabs.takeBadgeDirty()) self.ui_dirty = true;
            const scrolled = self.autoScroll();
            // Animated labels need regular frames while they are moving.
            const connecting = self.tabs.anyConnecting() or self.marqueeRunning();
            if (connecting) self.ui_dirty = true;
            if (self.tabs.reapExited() > 0) {
                self.hover_tab = null;
                self.tab_drag = null;
                self.ui_dirty = true;
                if (self.tabs.count == 0) self.running = false;
            }
            self.expireToast();

            const now = sdl.ticks();
            self.tickCursorBlink(now, had_input);
            self.pollConfigReload(now);
            // Honour DECSET 2026 (Synchronized Output): while a TUI like agy is
            // mid-frame redraw, briefly hold presenting so half-cleared rows
            // never flash on screen.
            const syncing = if (self.tabs.active()) |tab| tab.active().terminal.sync_output else false;
            var hold_for_sync = false;
            if (syncing) {
                if (self.sync_since_ms == null) self.sync_since_ms = now;
                if (now -| self.sync_since_ms.? < SYNC_HOLD_MS) hold_for_sync = true;
            } else {
                self.sync_since_ms = null;
            }

            // Keep draining a busy pty, but do not draw a complete window for
            // every chunk it yields. Input and interface changes draw at once;
            // a final dirty screen also draws when the burst goes quiet.
            const output_only = had_output and !had_input and !scrolled and !self.ui_dirty;
            if (!hold_for_sync and (!output_only or self.last_frame_ms == null or
                now -| self.last_frame_ms.? >= OUTPUT_FRAME_MS))
            {
                self.render();
            }

            if (had_input or had_output or scrolled or hold_for_sync) {
                self.pacer.activity(now);
                if (hold_for_sync and !had_output and !had_input) {
                    self.tabs.awaitEcho(2);
                }
                continue;
            }
            // Cap animated frames even when the renderer has no vsync. The
            // wait still returns immediately for an SDL input event.
            var event: sdl.Event = undefined;
            const wait_ms = if (connecting) IdlePacer.FRAME_MS else self.pacer.waitMs(now);
            if (sdl.waitEventTimeout(&event, wait_ms)) {
                self.handleEvent(&event);
                self.pacer.activity(sdl.ticks());
            }
        }
    }

    fn pumpEvents(self: *App) bool {
        var event: sdl.Event = undefined;
        var any = false;
        while (sdl.pollEvent(&event)) {
            self.handleEvent(&event);
            any = true;
        }
        return any;
    }

    fn handleEvent(self: *App, event: *const sdl.Event) void {
        switch (event.type_) {
            sdl.EVENT_QUIT => self.running = false,
            sdl.EVENT_WINDOW_EXPOSED => self.ui_dirty = true,
            sdl.EVENT_WINDOW_MOVED, sdl.EVENT_WINDOW_MAXIMIZED, sdl.EVENT_WINDOW_RESTORED => {
                self.recordWindowGeometry();
            },
            sdl.EVENT_WINDOW_RESIZED, sdl.EVENT_WINDOW_PIXEL_SIZE_CHANGED => {
                self.ui_dirty = true;
                self.applyGeometry();
                self.recordWindowGeometry();
            },
            sdl.EVENT_KEY_DOWN => {
                self.ui_dirty = true;
                self.onKeyDown(event.key);
            },
            sdl.EVENT_TEXT_INPUT => {
                self.ui_dirty = true;
                self.onTextInput(event.text);
            },
            sdl.EVENT_MOUSE_BUTTON_DOWN => {
                self.ui_dirty = true;
                self.onMouseDown(event.button);
            },
            sdl.EVENT_MOUSE_BUTTON_UP => {
                self.ui_dirty = true;
                self.onMouseUp(event.button);
            },
            // Mouse motion marks `ui_dirty` only when hover/drag/selection
            // actually changes, avoiding 60fps idle redraws on cursor moves.
            sdl.EVENT_MOUSE_MOTION => self.onMouseMotion(event.motion),
            sdl.EVENT_MOUSE_WHEEL => self.onWheel(event.wheel),
            else => {},
        }
    }

    // -- input -------------------------------------------------------------

    fn onKeyDown(self: *App, ev: sdl.KeyboardEvent) void {
        const mods = ev.mod;
        const key = ev.key;
        // Only the press in flight may claim the text event that follows it.
        self.text_gate.keyPressed();
        if (!isModifierKey(key)) {
            self.pending_key = .{ .key = key, .mods = mods, .repeat = ev.repeat };
        }

        if (self.menu != null) {
            // Any key dismisses it; Escape is just the obvious one.
            self.menu = null;
            self.ui_dirty = true;
            if (key == sdl.SDLK_ESCAPE) return;
        }

        if (self.picker != null) {
            self.pickerKey(key);
            return;
        }

        if (self.search != null) {
            if (shortcutForWithBindings(key, mods, self.bindings[0..self.binding_count])) |action| {
                if (action == .find) {
                    self.text_gate.claim();
                    return;
                }
            }
            self.searchKey(key, mods);
            return;
        }

        if (shortcutForWithBindings(key, mods, self.bindings[0..self.binding_count])) |action| {
            // Auto-repeat is for typing, not for commands. Held a moment too
            // long, Cmd+C used to run twice -- and the second run reported on
            // a selection the first had already taken -- while Cmd+W would
            // have gone on closing panes.
            if (!ev.repeat) self.run_action(action);
            self.text_gate.claim();
            return;
        }

        const tab = self.tabs.active() orelse return;

        // Ctrl+C copies when something is selected and interrupts when it is
        // not. In a terminal Ctrl+C is the interrupt and cannot simply become
        // copy, but with a selection on screen that is plainly what was meant
        // -- and with none, nothing is taken away.
        if (!ev.repeat and mods & sdl.KMOD_CTRL != 0 and !isAppMod(mods) and key == sdl.SDLK_C) {
            if (self.selection) |sel| {
                if (!sel.isEmpty()) {
                    self.copy();
                    self.clearSelection();
                    return;
                }
            }
        }

        // Shift+PageUp/PageDown scroll the history rather than reaching the
        // shell, so they are answered before the jump back to the prompt below.
        if (mods & sdl.KMOD_SHIFT != 0) {
            const page: i32 = @intCast(self.rows);
            switch (key) {
                sdl.SDLK_PAGEUP => {
                    tab.active().terminal.scrollView(page);
                    return;
                },
                sdl.SDLK_PAGEDOWN => {
                    tab.active().terminal.scrollView(-page);
                    return;
                },
                else => {},
            }
        }

        // A pane whose ssh dropped has no one to type to; it answers only
        // to the two choices its notice offers.
        if (tab.active().lost) {
            if (!ev.repeat) switch (key) {
                sdl.SDLK_RETURN => self.reconnect(),
                sdl.SDLK_ESCAPE => self.run_action(.close_pane),
                else => {},
            };
            self.text_gate.claim();
            return;
        }

        var buf: [32]u8 = undefined;
        const kitty = tab.active().terminal.kittyFlags();
        const bytes = encodeKeyKitty(key, mods, kitty, ev.repeat, &buf) orelse return;
        if (bytes.len == 0) return;

        // Only now is the press certainly the shell's, and only now do the
        // view and the selection follow it. Doing this any earlier caught the
        // bare modifier press that begins every shortcut: holding Command
        // wiped the selection a fraction of a second before Cmd+C asked for
        // it, so copy could only ever report that nothing was selected.
        tab.active().terminal.scrollToBottom();
        self.clearSelection();
        // A key that produced its own bytes must not also arrive as text.
        self.pending_key = null;
        self.text_gate.claim();
        tab.active().pty.write(bytes) catch {};
        self.pty_wrote = true;
    }

    fn run_action(self: *App, action: Action) void {
        switch (action) {
            .new_tab => self.newShellTab(),
            .close_tab => self.closeActiveTab(),
            .ssh_picker => self.openPicker(),
            .command_palette => self.openPalette(),
            .find => self.openSearch(),
            .clear_scrollback => {
                if (self.tabs.active()) |tab| {
                    tab.active().terminal.clearScrollback();
                    self.clearSelection();
                    self.showToast("scrollback cleared", .{});
                }
            },
            .reload_config => self.reloadConfigManual(),
            .paste => self.paste(),
            .copy_line => self.copy(),
            .prev_tab => {
                self.tabs.prev();
                self.clearSelection();
            },
            .next_tab => {
                self.tabs.next();
                self.clearSelection();
            },
            .select_tab => |i| {
                self.tabs.switchTo(i) catch {};
                self.clearSelection();
            },
            .zoom_in => self.setFontPoints(font.stepPoints(self.font_points, 1)),
            .zoom_out => self.setFontPoints(font.stepPoints(self.font_points, -1)),
            .zoom_reset => self.setFontPoints(font.default_points),
            .split_right => self.splitPane(.horizontal),
            .split_down => self.splitPane(.vertical),
            .zoom_pane => self.toggleZoomPane(),
            .equalize_panes => self.equalizePanes(),
            .resize_left => self.resizePaneByKey(.left),
            .resize_right => self.resizePaneByKey(.right),
            .resize_up => self.resizePaneByKey(.up),
            .resize_down => self.resizePaneByKey(.down),
            .close_pane => {
                self.tabs.closeActivePane() catch {};
                self.hover_divider = null;
                self.divider_drag = null;
                self.clearSelection();
                if (self.tabs.count == 0) self.running = false;
            },
            .focus_left => self.focusPane(.left),
            .focus_right => self.focusPane(.right),
            .focus_up => self.focusPane(.up),
            .focus_down => self.focusPane(.down),
            .prev_prompt => self.jumpPrompt(true),
            .next_prompt => self.jumpPrompt(false),
            .toggle_theme => {
                self.theme_kind = theme.toggle(self.theme_kind);
                self.rebuildTheme();
                self.showToast("theme: {s}", .{self.th().name});
            },
            .toggle_highlight => {
                self.highlight_enabled = !self.highlight_enabled;
                self.showToast("highlighting: {s}", .{
                    if (self.highlight_enabled) "on" else "off",
                });
            },
        }
    }

    fn setFontPoints(self: *App, points: u32) void {
        if (points == self.font_points) return;
        self.font_points = points;
        self.applyGeometry();
        self.showToast("font: {d}pt", .{points});
    }

    fn onTextInput(self: *App, ev: sdl.TextInputEvent) void {
        const pending = self.pending_key;
        self.pending_key = null;
        if (self.text_gate.consumeText()) return;
        const text = ev.text orelse return;
        const raw = std.mem.span(text);
        if (self.picker != null) {
            self.pickerText(raw);
            return;
        }
        if (self.search != null) {
            self.searchText(raw);
            return;
        }
        const tab = self.tabs.active() orelse return;
        if (tab.active().lost) return;
        // Ordinary characters arrive here rather than as key presses, so this
        // is where typing invalidates what was highlighted.
        tab.active().terminal.scrollToBottom();
        self.clearSelection();
        const kitty = tab.active().terminal.kittyFlags();
        if (kitty & 8 != 0) {
            var buf: [128]u8 = undefined;
            const encoded = encodeTextKitty(raw, pending, kitty, &buf);
            tab.active().pty.write(encoded) catch {};
        } else {
            tab.active().pty.write(raw) catch {};
        }
        self.pty_wrote = true;
    }

    /// Mouse positions arrive in window points; the grid is laid out in
    /// backbuffer pixels, so they have to be scaled on a HiDPI display.
    fn onMouseDown(self: *App, ev: sdl.MouseButtonEvent) void {
        const scale: f32 = self.density;
        const x = ev.x * scale;
        const y = ev.y * scale;

        // A menu already open takes the next click, whichever button it is.
        if (self.menu) |m| {
            const box = self.menuBox(m);
            if (box.hit(x, y)) |i| self.runMenuItem(@fromBackingInt(@intCast(m.start() + i)));
            self.menu = null;
            self.ui_dirty = true;
            return;
        }

        // So does the host picker, and for the same reason: it is modal, and
        // nothing behind it may answer a click aimed at it. It has to be asked
        // before the mouse is offered to the program in the terminal below --
        // taking it in the other order is what made the picker keyboard-only
        // whenever whatever was running underneath had asked for the mouse.
        if (self.picker) |p| {
            self.ui_dirty = true;
            if (ev.button != sdl.BUTTON_LEFT) return;
            const layout = self.renderer.picker(
                self.pickerRows(),
                @floatFromInt(self.win_w),
                @floatFromInt(self.win_h),
            );
            if (layout.hitRow(x, y, p.selected)) |i| {
                self.picker.?.selected = i;
                self.connectSelected();
            } else if (!layout.contains(x, y)) {
                self.closePicker();
            }
            return;
        }

        self.traceMouse("down", y);

        if (ev.button == sdl.BUTTON_RIGHT) {
            if (y < self.title_h) return;
            const over_tabs = y < self.chromeH();
            if (over_tabs) {
                const bar = self.renderer.tabBar(self.tabs.count, @floatFromInt(self.win_w));
                const idx = switch (bar.hit(x, y - self.title_h)) {
                    .tab, .close => |i| i,
                    else => return,
                };
                self.tabs.switchTo(idx) catch return;
                self.clearSelection();
            } else if (self.tabs.active()) |tab| {
                const cell = self.renderer.cellAtTab(self.chromeH(), x, y);
                if (tab.paneAt(self.tabs.area, cell.col, cell.row)) |id| {
                    if (tab.focused != id) {
                        tab.focused = id;
                        self.clearSelection();
                    }
                }
            }
            self.menu = .{ .x = x, .y = y, .tabs = over_tabs };
            self.setPointerCursor(.default);
            self.ui_dirty = true;
            return;
        }

        // Left-click on a split divider resizes it (double-click resets 50/50).
        if (ev.button == sdl.BUTTON_LEFT and y >= self.chromeH()) {
            if (self.hitActiveDivider(x, y)) |div| {
                if (ev.clicks >= 2) {
                    if (self.tabs.resetDivider(div.node)) {
                        self.clearSelection();
                        self.showToast("split reset 50/50", .{});
                    }
                } else {
                    self.divider_drag = .{ .node = div.node, .dir = div.dir };
                    self.hover_divider = div.node;
                    self.setPointerCursor(if (div.dir == .horizontal) .ew_resize else .ns_resize);
                    self.ui_dirty = true;
                }
                return;
            }
        }

        // A terminal click first chooses its pane. Mouse-aware programs in a
        // previously focused pane must not steal a click aimed at a sibling,
        // and the first click that switches focus onto a TUI pane focuses it
        // cleanly without firing an unintended click inside that TUI.
        var switched_pane = false;
        if (y >= self.chromeH()) {
            const tab = self.tabs.active() orelse return;
            const cell = self.renderer.cellAtTab(self.chromeH(), x, y);
            if (tab.paneAt(self.tabs.area, cell.col, cell.row)) |id| {
                if (tab.focused != id) {
                    tab.focused = id;
                    self.clearSelection();
                    self.ui_dirty = true;
                    switched_pane = true;
                }
            }
        }
        if (self.mouseIsProgrammes(y)) {
            if (switched_pane) return;
            if (self.reportMouse(ev.button - 1, x, y, true)) {
                if (ev.button == sdl.BUTTON_LEFT) self.swallowed_press = .{ .x = x, .y = y };
                return;
            }
        }
        if (ev.button != sdl.BUTTON_LEFT) return;

        // The title strip belongs to the window: clicks there drag it.
        if (y < self.title_h) return;

        // Below the chrome is the terminal: a press there starts a selection.
        if (y >= self.chromeH()) {
            const tab = self.tabs.active() orelse return;
            const t = &tab.active().terminal;
            const at = self.renderer.cellAt(t, self.activePaneRect(tab), self.chromeH(), x, y);
            // Held against the buffer rather than the viewport, so scrolling
            // moves the view across the selection instead of dragging it along.
            const abs = t.absRow(at.row);
            if (ev.clicks >= 3) {
                self.selection = term.lineSelection(t, abs);
                self.dragging = false;
            } else if (ev.clicks == 2) {
                self.selection = term.wordSelection(t, abs, at.col);
                self.dragging = false;
            } else {
                self.selection = .{
                    .anchor_row = abs,
                    .anchor_col = at.col,
                    .head_row = abs,
                    .head_col = at.col,
                    .rect = sdl.modState() & sdl.KMOD_ALT != 0,
                };
                self.dragging = true;
            }
            self.drag_y = y;
            self.ui_dirty = true;
            self.traceMouse("selection started", y);
            return;
        }

        const bar = self.renderer.tabBar(self.tabs.count, @floatFromInt(self.win_w));
        switch (bar.hit(x, y - self.title_h)) {
            .new_tab => self.newShellTab(),
            .ssh_menu => self.openPicker(),
            .tab => |i| {
                self.tabs.switchTo(i) catch {};
                self.tab_drag = i;
            },
            .close => |i| {
                self.tabs.closeTab(i) catch {};
                self.hover_tab = null;
                self.tab_drag = null;
                if (self.tabs.count == 0) self.running = false;
            },
            .none => {},
        }
    }

    fn shiftHeld() bool {
        return sdl.modState() & sdl.KMOD_SHIFT != 0;
    }

    /// Whether a mouse event is the program's to handle rather than ztabb's.
    ///
    /// Shift is the way back to the terminal's own selection while something
    /// holds the mouse -- vim, htop, a coding agent in a pane. Without it
    /// there is no way to copy anything off the screen while such a program is
    /// running, since every press and drag goes straight to it. It is also why
    /// no keyboard binding uses Shift.
    ///
    /// Kept apart from the event handlers so the rule can be checked: this is
    /// a decision about where input goes, and getting it wrong is silent.
    fn mouseGoesToProgram(y: f32, chrome_h: f32, wants_mouse: bool, shift: bool) bool {
        if (y < chrome_h) return false; // the title strip and the tab bar
        if (shift) return false; // asked for ztabb's selection instead
        return wants_mouse;
    }

    /// Prints what the mouse did and where it went, when `ZTABB_TRACE` is set.
    ///
    /// Where a mouse event goes is decided from things that leave no trace on
    /// screen -- whether Shift was down when the button went down, what the
    /// program asked for, whether a selection was started -- and the symptom of
    /// any of them being wrong is the same: dragging simply does nothing.
    /// Printed, they say which one it was.
    fn traceMouse(self: *App, what: []const u8, y: f32) void {
        if (!traceOn()) return;

        const tab = self.tabs.active() orelse return;
        const t = &tab.active().terminal;
        const m = t.mouse;
        std.debug.print(
            "ZTRACE mouse {s}: shift={} to_program={} " ++
                "modes[1000={} 1002={} 1003={} sgr={}] alt={} dragging={} selection={}\n",
            .{
                what,
                shiftHeld(),
                self.mouseIsProgrammes(y),
                m.buttons,
                m.drag,
                m.any_motion,
                m.sgr,
                t.onAltScreen(),
                self.dragging,
                self.selection != null,
            },
        );
    }

    /// Whether `ZTABB_TRACE` was set. Read once.
    fn traceOn() bool {
        const gate = struct {
            var on: ?bool = null;
        };
        if (gate.on == null) gate.on = std.c.getenv("ZTABB_TRACE") != null;
        return gate.on.?;
    }

    /// Whether the pointer at `y` belongs to the program in the terminal
    /// rather than to ztabb.
    fn mouseIsProgrammes(self: *App, y: f32) bool {
        const tab = self.tabs.active() orelse return false;
        const wants = tab.active().terminal.mouse.wants();
        return mouseGoesToProgram(y, self.chromeH(), wants, shiftHeld());
    }

    /// Which button a motion event says is held, in the protocol's numbering.
    /// The lowest one, when several are: a report carries only one.
    fn heldButton(state: u32) ?u8 {
        if (state & sdl.BUTTON_LMASK != 0) return 0;
        if (state & sdl.BUTTON_MMASK != 0) return 1;
        if (state & sdl.BUTTON_RMASK != 0) return 2;
        return null;
    }

    /// Sends the pointer's new position to the program, if it asked to hear
    /// about movement.
    ///
    /// Once per cell, not once per pixel: the protocol counts in cells, and a
    /// report for every pixel of a quick drag across a window would be
    /// thousands of them down a pipe the program is trying to read.
    fn reportMotion(self: *App, state: u32, x: f32, y: f32) void {
        const tab = self.tabs.active() orelse return;
        const p = tab.active();
        const held = heldButton(state);
        if (!p.terminal.mouse.wantsMotion(held != null)) return;

        const at = self.renderer.cellAt(
            &p.terminal,
            self.activePaneRect(tab),
            self.chromeH(),
            x,
            y,
        );
        if (self.last_motion_cell) |last| {
            if (last.col == at.col and last.row == at.row) return;
        }
        self.last_motion_cell = .{ .col = at.col, .row = at.row };

        var buf: [32]u8 = undefined;
        const report = p.terminal.mouse.encode(
            &buf,
            term.MouseMode.motionCode(held),
            at.col,
            at.row,
            true,
        );
        if (report.len > 0) p.pty.write(report) catch {};
    }

    /// Sends a mouse event to the program, if it asked for them.
    /// Returns true when the event was its business rather than ours.
    fn reportMouse(self: *App, button: u8, x: f32, y: f32, pressed: bool) bool {
        const tab = self.tabs.active() orelse return false;
        const p = tab.active();
        if (!p.terminal.mouse.wants()) return false;

        const at = self.renderer.cellAt(
            &p.terminal,
            self.activePaneRect(tab),
            self.chromeH(),
            x,
            y,
        );
        var buf: [32]u8 = undefined;
        const report = p.terminal.mouse.encode(&buf, button, at.col, at.row, pressed);
        if (report.len > 0) p.pty.write(report) catch {};
        return true;
    }

    fn onMouseUp(self: *App, ev: sdl.MouseButtonEvent) void {
        self.traceMouse("up", ev.y * self.density);
        const was_dragging = self.dragging;
        self.dragging = false;
        // Shift+click on a link, without dragging, opens it.
        if (was_dragging and ev.button == sdl.BUTTON_LEFT and shiftHeld()) {
            if (self.selection) |sel| if (!sel.active) self.openLinkAt(sel.anchor_row, sel.anchor_col);
        }
        const was_divider_drag = self.divider_drag != null and ev.button == sdl.BUTTON_LEFT;
        if (was_divider_drag) {
            self.divider_drag = null;
            self.ui_dirty = true;
            self.updatePointerFeedback(ev.x * self.density, ev.y * self.density);
            return;
        }
        const was_tab_drag = self.tab_drag != null and ev.button == sdl.BUTTON_LEFT;
        if (ev.button == sdl.BUTTON_LEFT) self.tab_drag = null;
        self.swallowed_press = null;
        self.last_motion_cell = null;
        if (was_tab_drag) return;
        // A modal swallowed the press; the program must not be handed the
        // release on its own, which it would read as a click it never saw begin.
        if (self.picker != null or self.menu != null) return;
        const scale: f32 = self.density;
        const y = ev.y * scale;
        if (self.mouseIsProgrammes(y)) {
            _ = self.reportMouse(ev.button - 1, ev.x * scale, y, false);
        }
    }

    /// The geometry of the open menu.
    fn menuBox(self: *const App, m: MenuState) rnd.Menu {
        return self.renderer.menuAt(
            m.end() - m.start(),
            if (m.tabs) menu_cells else pane_menu_cells,
            m.x,
            m.y,
            @floatFromInt(self.win_w),
            @floatFromInt(self.win_h),
        );
    }

    /// Whether each menu item can be chosen right now.
    fn menuEnabled(self: *App) [menu_labels.len]bool {
        const has_selection = if (self.selection) |sel| !sel.isEmpty() else false;
        const tab = self.tabs.active();
        const many_panes = if (tab) |t| t.paneCount() > 1 else false;
        return .{
            has_selection,
            true,
            tab != null,
            tab != null,
            many_panes,
            many_panes,
            many_panes or tab != null,
            tab != null,
            tab != null and self.tabs.active_idx > 0,
            tab != null and self.tabs.active_idx + 1 < self.tabs.count,
            tab != null,
        };
    }

    fn runMenuItem(self: *App, item: MenuItem) void {
        const on = self.menuEnabled();
        if (!on[@backingInt(item)]) return;
        switch (item) {
            .copy => self.copy(),
            .paste => self.paste(),
            .split_right => self.splitPane(.horizontal),
            .split_down => self.splitPane(.vertical),
            .zoom_pane => self.toggleZoomPane(),
            .equalize_panes => self.equalizePanes(),
            .close_pane => {
                self.tabs.closeActivePane() catch {};
                self.hover_divider = null;
                self.divider_drag = null;
                self.clearSelection();
                if (self.tabs.count == 0) self.running = false;
            },
            .close_tab, .close_left, .close_right, .close_all => {
                const start = switch (item) {
                    .close_tab => self.tabs.active_idx,
                    .close_right => self.tabs.active_idx + 1,
                    else => 0,
                };
                const end = switch (item) {
                    .close_tab => self.tabs.active_idx + 1,
                    .close_left => self.tabs.active_idx,
                    else => self.tabs.count,
                };
                self.tabs.closeRange(start, end) catch return;
                self.hover_tab = null;
                self.tab_drag = null;
                self.clearSelection();
                if (self.tabs.count == 0) self.running = false;
            },
        }
    }

    /// Extends the selection while a drag is in progress.
    fn onMouseMotion(self: *App, ev: sdl.MouseMotionEvent) void {
        if (self.menu) |*m| {
            const scale: f32 = self.density;
            const was = m.hovered;
            m.hovered = self.menuBox(m.*).hit(ev.x * scale, ev.y * scale);
            if (was != m.hovered) self.ui_dirty = true;
            return;
        }
        const hover_scale: f32 = self.density;
        const mx = ev.x * hover_scale;
        const my = ev.y * hover_scale;

        if (self.picker) |*p| {
            const layout = self.renderer.picker(
                self.pickerRows(),
                @floatFromInt(self.win_w),
                @floatFromInt(self.win_h),
            );
            const was = p.hovered;
            p.hovered = layout.hitRow(mx, my, p.selected);
            if (was != p.hovered) self.ui_dirty = true;
            self.setPointerCursor(if (p.hovered != null) .pointer else .default);
            return;
        }

        if (self.divider_drag) |drag| {
            if (ev.state & sdl.BUTTON_LMASK == 0) {
                self.divider_drag = null;
                self.ui_dirty = true;
                self.updatePointerFeedback(mx, my);
            } else {
                const coord = self.renderer.cellCoordAtTab(self.chromeH(), mx, my);
                const pos = if (drag.dir == .horizontal) coord.col else coord.row;
                if (self.tabs.resizeDividerAt(drag.node, pos)) {
                    self.clearSelection();
                    self.ui_dirty = true;
                }
                return;
            }
        }

        self.noteHover(mx, my);
        self.updatePointerFeedback(mx, my);

        if (self.tab_drag) |from| {
            if (ev.state & sdl.BUTTON_LMASK == 0) {
                self.tab_drag = null;
            } else {
                const bar = self.renderer.tabBar(self.tabs.count, @floatFromInt(self.win_w));
                const target: ?usize = switch (bar.hit(mx, my - self.title_h)) {
                    .tab => |i| i,
                    .close => |i| i,
                    else => null,
                };
                if (target) |to| {
                    if (self.tabs.moveTab(from, to)) |_| {
                        self.tab_drag = to;
                        self.ui_dirty = true;
                    } else |_| {
                        self.tab_drag = null;
                    }
                }
                return;
            }
        }

        // Dragging after a press the program took is someone trying to select
        // text, not to work the program. Say how, the first time only.
        if (self.swallowed_press) |from| {
            const cw: f32 = @floatFromInt(self.renderer.cellW());
            if (@abs(mx - from.x) > cw * 2 or @abs(my - from.y) > cw * 2) {
                if (!self.hinted_shift_select) {
                    self.hinted_shift_select = true;
                    self.showToast("hold Shift to select while a program has the mouse", .{});
                }
                self.swallowed_press = null;
            }
        }

        // Movement belongs to the program when it asked for it -- unless Shift
        // is held, or a selection of ours is being dragged, in which case the
        // press that began it was never the program's.
        if (!self.dragging and self.mouseIsProgrammes(my)) {
            self.reportMotion(ev.state, mx, my);
        }

        if (!self.dragging) return;
        const tab = self.tabs.active() orelse return;
        const scale: f32 = self.density;
        self.drag_y = ev.y * scale;
        const t = &tab.active().terminal;
        const at = self.renderer.cellAt(
            t,
            self.activePaneRect(tab),
            self.chromeH(),
            ev.x * scale,
            self.drag_y,
        );
        if (self.selection) |*sel| {
            sel.head_row = t.absRow(at.row);
            sel.head_col = at.col;
            sel.active = true;
            self.ui_dirty = true;
        }
    }

    /// Remembers which tab the pointer is resting on, if any.
    ///
    /// Only a name too long to fit does anything with it, and only while it is
    /// rested on: nothing in the bar moves unless it is being asked to.
    fn noteHover(self: *App, x: f32, y: f32) void {
        const was = self.hover_tab;
        self.hover_tab = null;
        if (y >= self.title_h and y < self.chromeH()) {
            const bar = self.renderer.tabBar(self.tabs.count, @floatFromInt(self.win_w));
            switch (bar.hit(x, y - self.title_h)) {
                .tab => |i| self.hover_tab = i,
                .close => |i| self.hover_tab = i,
                else => {},
            }
        }
        if (was != self.hover_tab) self.ui_dirty = true;
    }

    /// Whether a name is scrolling under the pointer, which has to be redrawn
    /// to scroll and must not let the window doze off while it does.
    fn marqueeRunning(self: *App) bool {
        const i = self.hover_tab orelse return false;
        if (i >= self.tabs.count) return false;
        const tab = &self.tabs.items[i];
        // The same rule the bar draws by, asked rather than restated: a copy
        // here would eventually disagree, and then a name would freeze
        // mid-slide or frames would be drawn for one that is not moving.
        return rnd.labelScrolls(
            true,
            tab.connecting,
            rnd.marqueeSpan(tab.labelParts()),
            self.labelBudget(),
        );
    }

    /// Cells a tab's name has to sit in, which is what decides whether it has
    /// to scroll to be read.
    fn labelBudget(self: *const App) u32 {
        const bar = self.renderer.tabBar(self.tabs.count, @floatFromInt(self.win_w));
        return self.renderer.tabLabelBudget(bar);
    }

    /// Keeps scrolling while a drag is held past the top or bottom of the grid.
    ///
    /// Motion events only arrive while the pointer moves, so holding it still
    /// beyond the edge has to go on working: this is asked every frame rather
    /// than waiting to be told. Returns whether anything moved, which is also
    /// what keeps the loop awake while it does.
    fn autoScroll(self: *App) bool {
        if (!self.dragging) return false;
        const tab = self.tabs.active() orelse return false;
        const t = &tab.active().terminal;

        const lines: i32 = if (self.drag_y < self.chromeH())
            1
        else if (self.drag_y > @as(f32, @floatFromInt(self.win_h)))
            -1
        else
            return false;

        const before = t.view_offset;
        t.scrollView(lines);
        if (t.view_offset == before) return false;

        // The far end follows the edge it is being dragged past, so the
        // selection grows by the line that just came into view.
        if (self.selection) |*sel| {
            const edge: u32 = if (lines > 0) 0 else t.rows - 1;
            sel.head_row = t.absRow(edge);
            sel.head_col = if (lines > 0) 0 else t.cols;
            sel.active = true;
        }
        self.ui_dirty = true;
        return true;
    }

    /// Where the terminal area begins, below the title strip and the tabs.
    fn chromeH(self: *const App) f32 {
        return self.title_h + @as(f32, @floatFromInt(self.renderer.cellH() * rnd.TAB_BAR_CELLS));
    }

    /// Lines a wheel notch moves, the usual convention.
    const WHEEL_LINES: i32 = 3;

    fn onWheel(self: *App, ev: sdl.MouseWheelEvent) void {
        if (self.menu != null) return;
        if (self.picker) |*p| {
            if (p.count == 0 or ev.y == 0) return;
            const step: usize = 1;
            if (ev.y > 0) {
                p.selected -|= step;
            } else {
                p.selected = @min(p.selected + step, p.count - 1);
            }
            p.hovered = null;
            self.ui_dirty = true;
            return;
        }
        const tab = self.tabs.active() orelse return;
        // Accumulate fractional trackpad scroll deltas so slow gestures stay
        // smooth instead of rounding down to zero.
        if ((ev.y > 0 and self.wheel_accum < 0) or (ev.y < 0 and self.wheel_accum > 0)) {
            self.wheel_accum = 0;
        }
        self.wheel_accum += ev.y * @as(f32, WHEEL_LINES);
        const lines: i32 = @intFromFloat(@trunc(self.wheel_accum));
        if (lines == 0) return;
        self.wheel_accum -= @floatFromInt(lines);
        self.ui_dirty = true;

        // Scroll whichever pane the pointer is over — native macOS/Linux
        // behaviour — without stealing keyboard focus from the active pane.
        const scale: f32 = self.density;
        const mx = ev.mouse_x * scale;
        const my = ev.mouse_y * scale;
        const target_id: u8 = if (my >= self.chromeH()) blk: {
            const cell = self.renderer.cellAtTab(self.chromeH(), mx, my);
            break :blk tab.paneAt(self.tabs.area, cell.col, cell.row) orelse tab.focused;
        } else tab.focused;
        const p = tab.pane(target_id) orelse tab.active();
        const up = lines > 0;
        const count: usize = @intCast(@abs(lines));

        // A program that asked for the mouse handles the wheel itself.
        if (p.terminal.mouse.wants()) {
            var rects: [panes.MAX_PANES]panes.Rect = @splat(.{});
            tab.layoutRects(self.tabs.area, &rects);
            const at = self.renderer.cellAt(
                &p.terminal,
                rects[target_id],
                self.chromeH(),
                mx,
                my,
            );
            var buf: [32]u8 = undefined;
            for (0..count) |_| {
                const report = p.terminal.mouse.encode(
                    &buf,
                    if (up) 64 else 65,
                    at.col,
                    at.row,
                    true,
                );
                if (report.len > 0) p.pty.write(report) catch {};
            }
            return;
        }

        // On the alternate screen there is no history to move through: the
        // program is drawing the whole window. Send it the arrows it would
        // have got from the keyboard, which is how a pager or an editor gets
        // scrolled by a wheel.
        if (p.terminal.onAltScreen()) {
            const arrow = if (up) "\x1b[A" else "\x1b[B";
            for (0..count) |_| p.pty.write(arrow) catch {};
            return;
        }

        p.terminal.scrollView(lines);
    }

    // -- commands ----------------------------------------------------------

    /// Drops the selection. Typing or switching tabs invalidates what was
    /// highlighted, and leaving it on screen would be a lie about what Cmd+C
    /// is about to copy.
    fn clearSelection(self: *App) void {
        if (self.selection != null) {
            self.selection = null;
            self.dragging = false;
            self.ui_dirty = true;
        }
    }

    fn activePaneRect(self: *const App, tab: *const tabs_mod.Tab) panes.Rect {
        var rects: [panes.MAX_PANES]panes.Rect = @splat(.{});
        tab.layoutRects(self.tabs.area, &rects);
        return rects[tab.focused];
    }

    fn hitActiveDivider(self: *App, x: f32, y: f32) ?panes.Divider {
        const tab = self.tabs.active() orelse return null;
        if (tab.isZoomed() or tab.paneCount() <= 1) return null;
        var divs_buf: [panes.MAX_DIVIDERS]panes.Divider = undefined;
        const divs = tab.tree.dividers(self.tabs.area, &divs_buf);
        return self.renderer.hitDivider(divs, self.chromeH(), x, y);
    }

    fn setPointerCursor(self: *App, kind: sdl.SystemCursor) void {
        if (self.active_cursor == kind) return;
        const cur = switch (kind) {
            .default => self.cursor_default,
            .text => self.cursor_text,
            .ew_resize => self.cursor_ew,
            .ns_resize => self.cursor_ns,
            .pointer => self.cursor_pointer orelse self.cursor_default,
        };
        if (cur) |c| {
            sdl.setCursor(c);
            self.active_cursor = kind;
        }
    }

    fn updatePointerFeedback(self: *App, x: f32, y: f32) void {
        if (self.picker != null or self.menu != null) {
            if (self.hover_divider != null) {
                self.hover_divider = null;
                self.ui_dirty = true;
            }
            self.setPointerCursor(.default);
            return;
        }
        if (self.divider_drag) |drag| {
            self.setPointerCursor(if (drag.dir == .horizontal) .ew_resize else .ns_resize);
            return;
        }
        if (y >= self.chromeH()) {
            if (self.hitActiveDivider(x, y)) |div| {
                if (self.hover_divider != div.node) {
                    self.hover_divider = div.node;
                    self.ui_dirty = true;
                }
                self.setPointerCursor(if (div.dir == .horizontal) .ew_resize else .ns_resize);
                return;
            }
        }
        if (self.hover_divider != null) {
            self.hover_divider = null;
            self.ui_dirty = true;
        }
        if (y < self.chromeH() or self.mouseIsProgrammes(y)) {
            self.setPointerCursor(.default);
        } else {
            self.setPointerCursor(.text);
        }
    }

    fn toggleZoomPane(self: *App) void {
        if (!self.tabs.toggleZoomActive()) return;
        self.hover_divider = null;
        self.divider_drag = null;
        self.clearSelection();
        const zoomed = if (self.tabs.active()) |t| t.isZoomed() else false;
        self.showToast("{s}", .{if (zoomed) "pane zoomed   Cmd+Enter" else "pane unzoomed"});
    }

    fn equalizePanes(self: *App) void {
        if (!self.tabs.equalizeActiveTab()) return;
        self.hover_divider = null;
        self.divider_drag = null;
        self.clearSelection();
        self.showToast("panes equalized", .{});
    }

    fn resizePaneByKey(self: *App, side: panes.Side) void {
        const step: u32 = switch (side) {
            .left, .right => 4,
            .up, .down => 2,
        };
        if (self.tabs.resizeActivePane(side, step)) {
            self.clearSelection();
            self.ui_dirty = true;
        }
    }

    fn splitPane(self: *App, dir: panes.Dir) void {
        _ = self.tabs.splitActive(dir) catch |err| {
            self.showToast("split: {s}", .{switch (err) {
                error.NoRoom => "not enough room",
                error.TooManyPanes => "too many panes",
                else => @errorName(err),
            }});
            return;
        };
        self.hover_divider = null;
        self.divider_drag = null;
        self.clearSelection();
    }

    fn focusPane(self: *App, side: panes.Side) void {
        const tab = self.tabs.active() orelse return;
        const before = tab.focused;
        self.tabs.focusPane(side);
        if (tab.focused == before) {
            if (side == .up) {
                self.jumpPrompt(true);
                return;
            }
            if (side == .down) {
                self.jumpPrompt(false);
                return;
            }
        }
        self.clearSelection();
    }

    fn jumpPrompt(self: *App, prev: bool) void {
        const tab = self.tabs.active() orelse return;
        const moved = if (prev)
            tab.active().terminal.jumpPrevPrompt()
        else
            tab.active().terminal.jumpNextPrompt();
        if (moved) self.ui_dirty = true;
    }

    fn newShellTab(self: *App) void {
        const cwd: ?[]const u8 = if (self.tabs.active()) |tab| blk: {
            const p = tab.active();
            break :blk if (p.remote == null and p.terminal.cwd_len > 0) p.terminal.cwdSlice() else null;
        } else null;
        _ = self.tabs.addShellInDir(self.cols, self.rows, cwd) catch |err| {
            self.showToast("new tab failed: {s}", .{@errorName(err)});
            return;
        };
    }

    fn closeActiveTab(self: *App) void {
        if (self.tabs.count == 0) {
            self.running = false;
            return;
        }
        self.tabs.closeTab(self.tabs.active_idx) catch {};
        self.hover_tab = null;
        self.tab_drag = null;
        if (self.tabs.count == 0) self.running = false;
    }

    fn paste(self: *App) void {
        const tab = self.tabs.active() orelse return;
        const text = sdl.getClipboardText();
        defer sdl.freeClipboardText(text);
        if (text.len == 0) return;
        tab.active().terminal.scrollToBottom();

        // When the program asked for bracketed paste, wrap the text in the
        // markers: that is how a shell tells pasted text from typing, and why
        // pasting a command does not run it until Enter.
        const bracketed = tab.active().terminal.bracketed_paste;
        if (self.paste_guard_enabled and needsPasteGuard(text, bracketed)) {
            const now = sdl.ticks();
            const hash = std.hash.Wyhash.hash(0, text);
            if (now >= self.paste_confirm_until or self.paste_confirm_hash != hash) {
                self.paste_confirm_until = now + 4000;
                self.paste_confirm_hash = hash;
                const lines = std.mem.count(u8, text, "\n") + 1;
                self.showToast("multiline paste ({d} lines) \xe2\x80\x94 press paste again to send", .{lines});
                return;
            }
        }
        self.paste_confirm_until = 0;

        // Through `writeAll`, not `pty.write`: a paste large enough to fill the
        // pipe is exactly what `write` gives up on, and a paste that arrives
        // half-typed is worse than one that does not arrive. `writeAll` drains
        // the child's echo between attempts, which is what unsticks it.
        var wanted: usize = 0;
        var sent: usize = 0;

        const paste_start = "\x1b[200~";
        const paste_end = "\x1b[201~";
        if (bracketed and self.tabs.writeAll(paste_start) != paste_start.len) {
            self.showToast("paste failed: bracket marker was not delivered", .{});
            return;
        }

        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        for (text) |c| {
            if (n == buf.len) {
                wanted += n;
                sent += self.tabs.writeAll(buf[0..n]);
                n = 0;
            }
            // A newline is Return on the wire. Inside the markers the program
            // sees it as pasted, so it is safe to send as-is; outside them it
            // would submit the line, which is the old hazard.
            buf[n] = if (c == '\n') '\r' else c;
            n += 1;
        }
        wanted += n;
        sent += self.tabs.writeAll(buf[0..n]);

        const closed = !bracketed or self.tabs.writeAll(paste_end) == paste_end.len;

        // Cut short only by a child that stopped reading for a whole second.
        // Said plainly, because the alternative is the user finding half a
        // command on the line and no reason for it.
        if (sent < wanted) {
            self.showToast("paste cut short: {d} of {d} bytes", .{ sent, wanted });
        } else if (!closed) {
            self.showToast("paste warning: closing marker was not delivered", .{});
        }
    }

    /// Copies the selection.
    ///
    /// With nothing selected it says so rather than copying something else.
    /// Falling back to the cursor's line looked helpful and was not: the
    /// clipboard quietly filled with the prompt, and the next paste inserted
    /// that instead of whatever the user thought they had copied.
    fn copy(self: *App) void {
        const tab = self.tabs.active() orelse return;
        const sel = self.selection orelse {
            if (traceOn()) std.debug.print("ZTRACE copy: no selection at all\n", .{});
            self.showToast("nothing selected", .{});
            return;
        };
        if (traceOn()) {
            std.debug.print(
                "ZTRACE copy: active={} anchor={d},{d} head={d},{d} abs_rows={d}\n",
                .{
                    sel.active,
                    sel.anchor_row,
                    sel.anchor_col,
                    sel.head_row,
                    sel.head_col,
                    tab.active().terminal.absRows(),
                },
            );
        }
        if (sel.isEmpty()) {
            self.showToast("nothing selected", .{});
            return;
        }

        const capacity = term.selectedTextCapacity(&tab.active().terminal, sel);
        const buf = self.gpa.alloc(u8, capacity + 1) catch {
            self.showToast("copy failed: out of memory", .{});
            return;
        };
        defer self.gpa.free(buf);
        const text = term.selectedText(&tab.active().terminal, sel, buf[0..capacity]);
        buf[text.len] = 0;
        sdl.setClipboardText(@ptrCast(buf.ptr));
        if (traceOn()) std.debug.print("ZTRACE copy: took {d} bytes\n", .{text.len});
        self.showToast("copied {d} chars", .{text.len});
    }

    /// Opens the URL at an absolute row and column of the focused pane.
    fn openLinkAt(self: *App, row: u32, col: u32) void {
        const tab = self.tabs.active() orelse return;
        var buf: [4096]u8 = undefined;
        const url = term.urlAt(&tab.active().terminal, row, col, &buf) orelse return;
        var z: [buf.len + 1]u8 = undefined;
        @memcpy(z[0..url.len], url);
        z[url.len] = 0;
        if (!sdl.openURL(@ptrCast(&z))) self.showToast("could not open link", .{});
    }

    /// Puts text programs copied with OSC 52 on the clipboard. Any pane may
    /// copy, not only the visible one: a copy is never sent to the background.
    fn takeClipboards(self: *App) void {
        for (self.tabs.items[0..self.tabs.count]) |*tab| {
            var ids: [panes.MAX_PANES]u8 = undefined;
            for (tab.paneIds(&ids)) |id| {
                const p = tab.pane(id) orelse continue;
                const text = p.terminal.takeClipboard() orelse continue;
                defer self.gpa.free(text);
                sdl.setClipboardText(text.ptr);
                self.showToast("copied {d} chars", .{text.len});
            }
        }
    }

    // -- ssh picker --------------------------------------------------------

    fn openPicker(self: *App) void {
        if (self.picker != null and self.picker.?.mode == .ssh) {
            self.closePicker();
            return;
        }
        self.search = null;
        // Refresh ~/.ssh/config so edits made while ztabb is open appear right away.
        if (ssh.load(self.gpa, self.io_backend.io())) |fresh| {
            self.hosts.deinit();
            self.hosts = fresh;
        } else |_| {}
        self.picker = .{ .mode = .ssh };
        self.rebuildPickerRows();
        self.setPointerCursor(.default);
        if (self.picker.?.count == 0) self.showToast("no hosts in ~/.ssh/config", .{});
    }

    fn openPalette(self: *App) void {
        if (self.picker != null and self.picker.?.mode == .palette) {
            self.closePicker();
            return;
        }
        self.search = null;
        self.picker = .{ .mode = .palette };
        self.rebuildPickerRows();
        self.setPointerCursor(.default);
    }

    fn formatHostDetail(host: ssh.Host, buf: *[128]u8) []const u8 {
        const has_user = host.user.len > 0;
        const has_host = host.hostname.len > 0;
        const has_port = host.port != 22;
        if (has_user and has_host and has_port) {
            return std.mem.print(buf, "{s}@{s}:{d}", .{ host.user, host.hostname, host.port }) catch host.hostname;
        }
        if (has_user and has_host) {
            return std.mem.print(buf, "{s}@{s}", .{ host.user, host.hostname }) catch host.hostname;
        }
        if (has_host and has_port) {
            return std.mem.print(buf, "{s}:{d}", .{ host.hostname, host.port }) catch host.hostname;
        }
        if (has_host) return host.hostname;
        return host.user;
    }

    fn rebuildPickerRows(self: *App) void {
        const p = &(self.picker.?);
        const query = p.queryText();
        p.hovered = null;

        if (p.mode == .palette) {
            var count: usize = 0;
            for (palette_entries, 0..) |entry, idx| {
                if (query.len > 0 and
                    !containsIgnoreCase(entry.name, query) and
                    !containsIgnoreCase(entry.shortcut, query)) continue;
                self.picker_rows[count] = .{
                    .alias = entry.name,
                    .detail = entry.shortcut,
                };
                self.picker_host_indices[count] = idx;
                count += 1;
            }
            p.count = count;
            if (count == 0) {
                p.selected = 0;
            } else if (p.selected >= count) {
                p.selected = count - 1;
            }
            return;
        }

        var usable: [ssh.MAX_HOSTS]ssh.Host = undefined;
        const hosts = self.hosts.connectable(&usable);

        var count: usize = 0;
        for (hosts, 0..) |h, host_index| {
            const detail = formatHostDetail(h, &self.picker_details[count]);
            if (query.len > 0 and
                !containsIgnoreCase(h.alias, query) and
                !containsIgnoreCase(detail, query) and
                !containsIgnoreCase(h.user, query)) continue;

            self.picker_rows[count] = .{
                .alias = h.alias,
                .detail = detail,
            };
            self.picker_host_indices[count] = host_index;
            count += 1;
        }
        p.count = count;
        if (count == 0) {
            p.selected = 0;
        } else if (p.selected >= count) {
            p.selected = count - 1;
        }
    }

    fn pickerRows(self: *const App) []const rnd.HostRow {
        const p = self.picker orelse return &.{};
        return self.picker_rows[0..p.count];
    }

    fn closePicker(self: *App) void {
        self.picker = null;
    }

    fn pickerKey(self: *App, key: u32) void {
        const p = &(self.picker.?);
        var claimed = true;
        switch (key) {
            sdl.SDLK_ESCAPE => {
                if (p.query_len > 0) {
                    p.query_len = 0;
                    self.rebuildPickerRows();
                } else {
                    self.closePicker();
                }
            },
            sdl.SDLK_BACKSPACE => {
                if (p.query_len > 0) {
                    p.query_len = previousUtf8Start(p.query[0..p.query_len]);
                    self.rebuildPickerRows();
                }
            },
            sdl.SDLK_UP => {
                if (p.count > 0) p.selected = (p.selected + p.count - 1) % p.count;
            },
            sdl.SDLK_DOWN => {
                if (p.count > 0) p.selected = (p.selected + 1) % p.count;
            },
            sdl.SDLK_HOME => p.selected = 0,
            sdl.SDLK_END => {
                if (p.count > 0) p.selected = p.count - 1;
            },
            sdl.SDLK_PAGEUP => p.selected -|= @min(p.selected, 10),
            sdl.SDLK_PAGEDOWN => {
                if (p.count > 0) p.selected = @min(p.selected + 10, p.count - 1);
            },
            sdl.SDLK_RETURN => self.connectSelected(),
            else => claimed = false,
        }
        if (claimed) self.text_gate.claim();
    }

    fn pickerText(self: *App, text: []const u8) void {
        const p = &(self.picker.?);
        if (text.len == 0 or text.len > p.query.len - p.query_len) return;
        @memcpy(p.query[p.query_len..][0..text.len], text);
        p.query_len += text.len;
        self.rebuildPickerRows();
    }

    /// Executes the highlighted command or opens the highlighted SSH host.
    fn connectSelected(self: *App) void {
        const p = self.picker orelse return;
        const mode = p.mode;
        const selected = p.selected;
        const count = p.count;
        self.closePicker();

        if (selected >= count) return;
        const item_index = self.picker_host_indices[selected];

        if (mode == .palette) {
            if (item_index < palette_entries.len) {
                self.run_action(palette_entries[item_index].action);
            }
            return;
        }

        var usable: [ssh.MAX_HOSTS]ssh.Host = undefined;
        const hosts = self.hosts.connectable(&usable);
        if (item_index >= hosts.len) return;

        var host = hosts[item_index];
        const opts = self.hosts.optionsFor(host.alias);
        host.keepalive = opts.keepalive;
        host.control_master = opts.control_master;
        host.connect_timeout = opts.connect_timeout;
        host.tcp_keepalive = opts.tcp_keepalive;
        _ = self.tabs.addSsh(host, self.cols, self.rows) catch |err| {
            self.showToast("ssh failed: {s}", .{@errorName(err)});
        };
    }

    // -- live user config --------------------------------------------------

    const CONFIG_POLL_MS: u64 = 1500;

    fn applyCursorDefaults(self: *App) void {
        for (self.tabs.slice()) |*tab| {
            var ids: [panes.MAX_PANES]u8 = undefined;
            for (tab.paneIds(&ids)) |id| {
                const p = tab.pane(id) orelse continue;
                p.terminal.cursor_style = self.default_cursor_style;
                p.terminal.cursor_blink = self.default_cursor_blink;
                p.terminal.dirty = true;
            }
        }
    }

    fn applyConfig(self: *App, cfg: config.Config, notify: bool) void {
        self.config_hash = cfg.hash;
        self.config_theme_kind = cfg.theme_kind;
        self.theme_overrides = cfg.colors;
        if (cfg.theme_kind) |tk| self.theme_kind = tk;
        self.rebuildTheme();
        if (cfg.highlight) |hl| self.highlight_enabled = hl;
        self.paste_guard_enabled = cfg.paste_guard;
        self.remember_window = cfg.remember_window;
        if (cfg.cursor_style) |cs| self.default_cursor_style = cs;
        if (cfg.cursor_blink) |cb| self.default_cursor_blink = cb;
        self.binding_count = cfg.binding_count;
        @memcpy(self.bindings[0..cfg.binding_count], cfg.bindings[0..cfg.binding_count]);
        if (cfg.font_points) |pt| {
            if (pt != self.font_points) {
                self.font_points = pt;
                if (self.win_w > 0) self.applyGeometry();
            }
        }
        self.applyCursorDefaults();
        self.ui_dirty = true;
        if (notify) self.showToast("config reloaded", .{});
    }

    fn resolveInitialWindowState(io: std.Io, cfg: ?config.Config) config.WindowState {
        var state = config.WindowState{};
        const remember = if (cfg) |c| c.remember_window else true;
        if (cfg) |c| {
            if (c.window_width) |w| state.width = w;
            if (c.window_height) |h| state.height = h;
        }
        if (remember) {
            if (config.loadWindowState(io)) |saved| {
                state = saved;
            }
        }
        var raw_bounds: [16]sdl.Rect = undefined;
        const rects = sdl.displayUsableBounds(&raw_bounds);
        var bounds: [16]config.DisplayBounds = undefined;
        for (rects, 0..) |r, i| {
            bounds[i] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        }
        return config.fitWindowToDisplays(state, bounds[0..rects.len]);
    }

    fn recordWindowGeometry(self: *App) void {
        if (!self.remember_window) return;
        const maximized = sdl.isWindowMaximized(self.window);
        const fullscreen = sdl.isWindowFullscreen(self.window);
        var next = self.window_state;
        next.maximized = maximized;
        if (!maximized and !fullscreen) {
            var w: i32 = 0;
            var h: i32 = 0;
            sdl.getWindowSize(self.window, &w, &h);
            if (w >= config.MIN_WINDOW_W and h >= config.MIN_WINDOW_H) {
                next.width = std.math.clamp(w, config.MIN_WINDOW_W, config.MAX_WINDOW_W);
                next.height = std.math.clamp(h, config.MIN_WINDOW_H, config.MAX_WINDOW_H);
            }
            var x: i32 = 0;
            var y: i32 = 0;
            if (sdl.getWindowPosition(self.window, &x, &y)) {
                next.x = x;
                next.y = y;
            }
        }
        if (next.width != self.window_state.width or
            next.height != self.window_state.height or
            next.x != self.window_state.x or
            next.y != self.window_state.y or
            next.maximized != self.window_state.maximized)
        {
            self.window_state = next;
            self.window_state_dirty = true;
            self.window_state_dirty_ms = sdl.ticks();
        }
    }

    fn pollConfigReload(self: *App, now: u64) void {
        if (self.remember_window and self.window_state_dirty and now -| self.window_state_dirty_ms >= 800) {
            self.window_state_dirty = false;
            config.saveWindowState(self.io_backend.io(), self.window_state);
        }
        if (now -| self.config_checked_ms < CONFIG_POLL_MS) return;
        self.config_checked_ms = now;
        const cfg = config.load(self.io_backend.io()) orelse return;
        if (cfg.hash == self.config_hash) return;
        self.applyConfig(cfg, true);
    }

    fn reloadConfigManual(self: *App) void {
        if (config.load(self.io_backend.io())) |cfg| {
            self.applyConfig(cfg, true);
        } else {
            self.showToast("no ~/.config/ztabb/config found", .{});
        }
    }

    fn reconnect(self: *App) void {
        self.tabs.reconnectActive() catch |err| {
            self.showToast("ssh failed: {s}", .{@errorName(err)});
        };
        self.ui_dirty = true;
    }

    // -- scrollback search -------------------------------------------------

    fn openSearch(self: *App) void {
        self.picker = null;
        if (self.search == null) {
            self.search = .{};
        }
        self.refreshSearch(false);
        self.ui_dirty = true;
    }

    fn closeSearch(self: *App) void {
        self.search = null;
        self.ui_dirty = true;
    }

    fn refreshSearch(self: *App, jump: bool) void {
        const s = &(self.search orelse return);
        const tab = self.tabs.active() orelse {
            s.summary = .{};
            return;
        };
        const t = &tab.active().terminal;
        s.summary = t.searchQuery(s.queryText(), s.wanted_idx);
        if (s.summary.total == 0) {
            s.wanted_idx = null;
        } else {
            s.wanted_idx = s.summary.current_idx;
            if (jump) {
                if (s.summary.current) |cur| t.scrollToAbsRow(cur.abs_row);
            }
        }
        self.ui_dirty = true;
    }

    fn stepSearch(self: *App, forward: bool) void {
        const s = &(self.search orelse return);
        if (s.summary.total == 0) {
            self.refreshSearch(true);
            return;
        }
        const total = s.summary.total;
        const cur = s.summary.current_idx;
        s.wanted_idx = if (forward)
            (cur + 1) % total
        else
            (cur + total - 1) % total;
        self.refreshSearch(true);
    }

    fn searchKey(self: *App, key: u32, mods: u16) void {
        const s = &(self.search orelse return);
        var claimed = true;
        switch (key) {
            sdl.SDLK_ESCAPE => self.closeSearch(),
            sdl.SDLK_BACKSPACE => {
                if (s.query_len > 0) {
                    s.query_len = previousUtf8Start(s.query[0..s.query_len]);
                    s.wanted_idx = null;
                    self.refreshSearch(true);
                }
            },
            sdl.SDLK_RETURN => self.stepSearch(mods & sdl.KMOD_SHIFT == 0),
            sdl.SDLK_DOWN => self.stepSearch(true),
            sdl.SDLK_UP => self.stepSearch(false),
            else => claimed = false,
        }
        if (claimed) self.text_gate.claim();
    }

    fn searchText(self: *App, text: []const u8) void {
        const s = &(self.search orelse return);
        if (text.len == 0 or text.len > s.query.len - s.query_len) return;
        @memcpy(s.query[s.query_len..][0..text.len], text);
        s.query_len += text.len;
        s.wanted_idx = null;
        self.refreshSearch(true);
    }

    // -- toast -------------------------------------------------------------

    fn showToast(self: *App, comptime fmt: []const u8, args: anytype) void {
        var t = Toast{ .buf = undefined, .len = 0, .until = sdl.ticks() + TOAST_MS };
        const written = std.mem.print(&t.buf, fmt, args) catch t.buf[0..0];
        t.len = written.len;
        self.toast = t;
        self.ui_dirty = true;
    }

    const CURSOR_BLINK_MS: u64 = 530;

    fn tickCursorBlink(self: *App, now: u64, had_input: bool) void {
        const blinking = if (self.tabs.active()) |tab| tab.active().terminal.cursor_blink else false;
        if (!blinking or had_input) {
            if (!self.cursor_blink_on) self.ui_dirty = true;
            self.cursor_blink_on = true;
            self.cursor_blink_ms = now;
            return;
        }
        if (now -| self.cursor_blink_ms >= CURSOR_BLINK_MS) {
            self.cursor_blink_on = !self.cursor_blink_on;
            self.cursor_blink_ms = now;
            self.ui_dirty = true;
        }
    }

    fn expireToast(self: *App) void {
        const t = self.toast orelse return;
        if (sdl.ticks() >= t.until) {
            self.toast = null;
            self.ui_dirty = true;
        }
    }

    // -- rendering ---------------------------------------------------------

    fn render(self: *App) void {
        // Redraw only when something actually changed. With vsync on, an
        // unconditional redraw would burn a GPU frame 60 times a second for a
        // window that is simply sitting at a prompt.
        // Every pane of the tab, not just the focused one: a split that is
        // being watched rather than typed into still has to repaint.
        const grid_dirty = if (self.tabs.active()) |tab| tab.anyDirty() else false;
        if (!self.ui_dirty and !grid_dirty) return;
        self.ui_dirty = false;

        const th_ = self.th();
        self.renderer.setThemeKind(th_.kind);
        sdl.setRenderDrawRgb(self.renderer.r, th_.bg);
        sdl.renderClear(self.renderer.r) catch return;

        const width: f32 = @floatFromInt(self.win_w);
        const height: f32 = @floatFromInt(self.win_h);
        const bar_h = self.title_h + @as(f32, @floatFromInt(self.renderer.cellH() * rnd.TAB_BAR_CELLS));

        const active = self.tabs.active();
        self.renderer.drawTitle(
            if (active) |tab| tab.labelParts().name else "ztabb",
            if (active) |tab| (if (tab.kind == .ssh) .remote else .terminal) else .terminal,
            th_,
            width,
            self.title_h,
            macos.trafficLightsWidth() * self.density,
        );
        self.renderer.drawTabBar(&self.tabs, th_, width, self.title_h, sdl.ticks(), self.hover_tab);

        if (self.tabs.active()) |tab| {
            var rects: [panes.MAX_PANES]panes.Rect = @splat(.{});
            tab.layoutRects(self.tabs.area, &rects);

            var ids: [panes.MAX_PANES]u8 = undefined;
            for (tab.paneIds(&ids)) |id| {
                if (rects[id].isEmpty()) continue;
                const p = tab.pane(id) orelse continue;
                const focused = id == tab.focused;

                var text_buf: [512]u8 = undefined;
                var color_buf: [512]u32 = undefined;
                // Only the focused pane gets the command colouring and the
                // selection: both are about the line being typed.
                const overlay = if (focused and self.highlight_enabled)
                    rnd.shellLineOverlay(&p.terminal, th_, &text_buf, &color_buf)
                else
                    null;
                self.renderer.drawPane(
                    &p.terminal,
                    th_,
                    rects[id],
                    bar_h,
                    overlay,
                    if (focused) self.selection else null,
                    .{
                        .focused = focused,
                        .cursor_phase_on = if (focused and p.terminal.cursor_blink) self.cursor_blink_on else true,
                        .search_query = if (focused and self.search != null) self.search.?.queryText() else "",
                        .search_current = if (focused and self.search != null) self.search.?.summary.current else null,
                    },
                );
                p.terminal.dirty = false;
                if (p.terminal.bell) p.terminal.bell = false;
            }
            if (!tab.isZoomed()) self.drawDividers(tab, bar_h, th_);
            self.updateWindowTitle(tab);
        }

        if (self.picker) |p| {
            if (p.mode == .palette) {
                self.renderer.drawCommandPalette(
                    self.pickerRows(),
                    p.selected,
                    p.hovered,
                    p.queryText(),
                    th_,
                    width,
                    height,
                );
            } else {
                self.renderer.drawHostPicker(
                    self.pickerRows(),
                    p.selected,
                    p.hovered,
                    p.queryText(),
                    th_,
                    width,
                    height,
                );
            }
        }
        if (self.menu) |m| {
            const on = self.menuEnabled();
            self.renderer.drawMenu(self.menuBox(m), menu_labels[m.start()..m.end()], on[m.start()..m.end()], m.hovered, th_);
        }
        if (self.search) |s| {
            self.renderer.drawSearchBar(s.queryText(), s.summary, th_, width, self.chromeH());
        }
        if (self.toast) |t| {
            self.renderer.drawToast(t.buf[0..t.len], th_, width, self.chromeH());
        }

        sdl.renderPresent(self.renderer.r);
        self.last_frame_ms = sdl.ticks();
    }

    /// The title bar carries the tab's own name and nothing else.
    ///
    /// Prefixing it with the application name produced "ztabb — dir" at the
    /// top of the window, which reads as the app talking about itself. The
    /// name of the program is already on the Dock icon and in the menu bar.
    /// A rule between neighbouring panes, highlighting whichever divider the
    /// pointer is hovering or dragging.
    fn drawDividers(
        self: *App,
        tab: *tabs_mod.Tab,
        top: f32,
        th_: *const theme.Theme,
    ) void {
        var divs_buf: [panes.MAX_DIVIDERS]panes.Divider = undefined;
        for (tab.tree.dividers(self.tabs.area, &divs_buf)) |d| {
            const highlighted = (self.divider_drag != null and self.divider_drag.?.node == d.node) or
                (self.hover_divider != null and self.hover_divider.? == d.node);
            self.renderer.drawDividerState(th_, d.rect, top, d.dir == .horizontal, highlighted);
        }
    }

    fn updateWindowTitle(self: *App, tab: *tabs_mod.Tab) void {
        var buf: [tabs_mod.MAX_LABEL + 16:0]u8 = undefined;
        var name_buf: [tabs_mod.MAX_LABEL * 2 + 8]u8 = undefined;
        const name = tab.displayName(&name_buf);
        const written = std.mem.printSentinel(&buf, "{s}", .{name}, 0) catch return;
        if (std.mem.eql(u8, written, std.mem.sliceTo(&self.title_buf, 0))) return;
        @memcpy(self.title_buf[0..written.len], written);
        self.title_buf[written.len] = 0;
        sdl.setWindowTitle(self.window, &self.title_buf);
    }
};

/// Decides whether the TEXT_INPUT event that follows a key press still needs
/// forwarding, or was already covered by the key handler.
///
/// SDL delivers TEXT_INPUT right after the KEY_DOWN that produced it, and not
/// at all for keys that produce no text. A flag cleared only by a TEXT_INPUT
/// therefore stays set after Enter or Ctrl+C and swallows the *next* character
/// typed, which looks like keys needing several presses to register.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    for (0..haystack.len - needle.len + 1) |start| {
        var matches = true;
        for (needle, 0..) |want, i| {
            if (std.ascii.toLower(haystack[start + i]) != std.ascii.toLower(want)) {
                matches = false;
                break;
            }
        }
        if (matches) return true;
    }
    return false;
}

fn previousUtf8Start(text: []const u8) usize {
    if (text.len == 0) return 0;
    var at = text.len - 1;
    while (at > 0 and text[at] & 0xc0 == 0x80) at -= 1;
    return at;
}

test "tab menu disables closing absent neighbours" {
    var app: App = undefined;
    app.tabs = tabs_mod.Tabs.init(std.testing.allocator);
    app.selection = null;
    const left = @backingInt(App.MenuItem.close_left);
    const right = @backingInt(App.MenuItem.close_right);
    const all = @backingInt(App.MenuItem.close_all);
    var on = app.menuEnabled();
    try std.testing.expect(!on[left] and !on[right] and !on[all]);

    app.tabs.count = 3;
    for (app.tabs.items[0..3]) |*tab| tab.tree = panes.Tree.single();
    for (0..3) |i| {
        app.tabs.active_idx = i;
        on = app.menuEnabled();
        try std.testing.expectEqual(i > 0, on[left]);
        try std.testing.expectEqual(i < 2, on[right]);
        try std.testing.expect(on[all]);
    }

    const menu = App.MenuState{ .x = 0, .y = 0, .tabs = true };
    try std.testing.expectEqualStrings("Close tab", App.menu_labels[menu.start()]);
    try std.testing.expectEqual(@as(usize, 4), menu.end() - menu.start());
}

test "SSH picker search is ASCII case insensitive" {
    try std.testing.expect(containsIgnoreCase("Production-DB", "production"));
    try std.testing.expect(containsIgnoreCase("deploy@example.com", "EXAMPLE"));
    try std.testing.expect(!containsIgnoreCase("staging", "prod"));
}

test "SSH picker backspace removes one UTF-8 codepoint" {
    try std.testing.expectEqual(@as(usize, 2), previousUtf8Start("abc"));
    try std.testing.expectEqual(@as(usize, 1), previousUtf8Start("a\u{44F}"));
    try std.testing.expectEqual(@as(usize, 0), previousUtf8Start("\u{44F}"));
}

pub const TextGate = struct {
    claimed: bool = false,

    /// Starts a new press. Anything an earlier press claimed is forgotten,
    /// because the text event it was waiting for is never coming.
    pub fn keyPressed(self: *TextGate) void {
        self.claimed = false;
    }

    /// The key handler already produced the bytes for this press.
    pub fn claim(self: *TextGate) void {
        self.claimed = true;
    }

    /// True when the text event duplicates what the key handler already sent.
    pub fn consumeText(self: *TextGate) bool {
        defer self.claimed = false;
        return self.claimed;
    }
};

pub fn needsPasteGuard(text: []const u8, bracketed: bool) bool {
    if (bracketed) return false;
    return std.mem.indexOfAny(u8, text, "\r\n") != null;
}

/// Something the key press asks ztabb itself to do, as opposed to bytes bound
/// for the shell.
pub const Action = union(enum) {
    new_tab,
    close_tab,
    ssh_picker,
    command_palette,
    find,
    clear_scrollback,
    reload_config,
    paste,
    copy_line,
    prev_tab,
    next_tab,
    select_tab: usize,
    split_right,
    split_down,
    zoom_pane,
    equalize_panes,
    resize_left,
    resize_right,
    resize_up,
    resize_down,
    close_pane,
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
};

/// The modifier that addresses ztabb rather than the shell.
///
/// Command, or Ctrl+Shift. Plain Ctrl is never enough: the shell needs Ctrl+C,
/// Ctrl+W and Ctrl+R. Both forms are accepted on every platform so there is a
/// working shortcut even where the system claims a Command combination for
/// itself (macOS binds Cmd+W to the window menu, for one).
pub fn isAppMod(mods: u16) bool {
    if (mods & sdl.KMOD_GUI != 0) return true;
    return mods & sdl.KMOD_CTRL != 0 and mods & sdl.KMOD_SHIFT != 0;
}

fn bindKeyMatches(bind_key: config.BindKey, key: u32) bool {
    return switch (bind_key) {
        .none => false,
        .char => |c| key == c,
        .enter => key == sdl.SDLK_RETURN,
        .up => key == sdl.SDLK_UP,
        .down => key == sdl.SDLK_DOWN,
        .left => key == sdl.SDLK_LEFT,
        .right => key == sdl.SDLK_RIGHT,
        .pageup => key == sdl.SDLK_PAGEUP,
        .pagedown => key == sdl.SDLK_PAGEDOWN,
        .home => key == sdl.SDLK_HOME,
        .end => key == sdl.SDLK_END,
    };
}

fn actionFromBind(act: config.BindAction) Action {
    return switch (act) {
        .new_tab => .new_tab,
        .close_pane => .close_pane,
        .ssh_picker => .ssh_picker,
        .command_palette => .command_palette,
        .find => .find,
        .paste => .paste,
        .copy_line => .copy_line,
        .prev_tab => .prev_tab,
        .next_tab => .next_tab,
        .split_right => .split_right,
        .split_down => .split_down,
        .zoom_pane => .zoom_pane,
        .equalize_panes => .equalize_panes,
        .resize_left => .resize_left,
        .resize_right => .resize_right,
        .resize_up => .resize_up,
        .resize_down => .resize_down,
        .focus_left => .focus_left,
        .focus_right => .focus_right,
        .focus_up => .focus_up,
        .focus_down => .focus_down,
        .prev_prompt => .prev_prompt,
        .next_prompt => .next_prompt,
        .zoom_in => .zoom_in,
        .zoom_out => .zoom_out,
        .zoom_reset => .zoom_reset,
        .toggle_theme => .toggle_theme,
        .toggle_highlight => .toggle_highlight,
        .clear_scrollback => .clear_scrollback,
        .reload_config => .reload_config,
    };
}

fn bindActionOf(action: Action) ?config.BindAction {
    return switch (action) {
        .new_tab => .new_tab,
        .close_tab, .close_pane => .close_pane,
        .ssh_picker => .ssh_picker,
        .command_palette => .command_palette,
        .find => .find,
        .paste => .paste,
        .copy_line => .copy_line,
        .prev_tab => .prev_tab,
        .next_tab => .next_tab,
        .split_right => .split_right,
        .split_down => .split_down,
        .zoom_pane => .zoom_pane,
        .equalize_panes => .equalize_panes,
        .resize_left => .resize_left,
        .resize_right => .resize_right,
        .resize_up => .resize_up,
        .resize_down => .resize_down,
        .focus_left => .focus_left,
        .focus_right => .focus_right,
        .focus_up => .focus_up,
        .focus_down => .focus_down,
        .prev_prompt => .prev_prompt,
        .next_prompt => .next_prompt,
        .zoom_in => .zoom_in,
        .zoom_out => .zoom_out,
        .zoom_reset => .zoom_reset,
        .toggle_theme => .toggle_theme,
        .toggle_highlight => .toggle_highlight,
        .clear_scrollback => .clear_scrollback,
        .reload_config => .reload_config,
        .select_tab => null,
    };
}

/// Resolves a key press against custom config bindings first, falling back to
/// the built-in shortcuts when the action was not rebound or unbound.
pub fn shortcutForWithBindings(key: u32, mods: u16, bindings: []const config.KeyBinding) ?Action {
    if (!isAppMod(mods)) return null;
    for (bindings) |b| {
        if (bindKeyMatches(b.key, key)) return actionFromBind(b.action);
    }
    const def = shortcutFor(key, mods) orelse return null;
    if (bindActionOf(def)) |def_bind| {
        for (bindings) |b| {
            if (b.action == def_bind) return null;
        }
    }
    return def;
}

/// The application action a key press maps to, or null when the press belongs
/// to the shell.
/// No binding uses Shift as an extra modifier: under the Ctrl+Shift form of
/// the app modifier, Shift is already spoken for, so a Shift variant would be
/// unreachable there. Every action gets its own key instead.
pub fn shortcutFor(key: u32, mods: u16) ?Action {
    if (!isAppMod(mods)) return null;

    return switch (key) {
        sdl.SDLK_T, sdl.SDLK_N => .new_tab,
        // Closes the pane, and the tab with it when that was the only one --
        // the same key for both, as terminals with panes generally do.
        sdl.SDLK_W => .close_pane,
        sdl.SDLK_S => .ssh_picker,
        sdl.SDLK_P => .command_palette,
        sdl.SDLK_F => .find,
        sdl.SDLK_V => .paste,
        sdl.SDLK_C => .copy_line,
        sdl.SDLK_D => .split_right,
        sdl.SDLK_E => .split_down,
        sdl.SDLK_RETURN => .zoom_pane,
        // Arrows rather than vim keys: nothing has to be learned to find them,
        // and the shell still gets the plain arrows. Adding Alt/Option resizes
        // the nearest split boundary instead of moving focus.
        sdl.SDLK_LEFT => if (mods & sdl.KMOD_ALT != 0) .resize_left else .focus_left,
        sdl.SDLK_RIGHT => if (mods & sdl.KMOD_ALT != 0) .resize_right else .focus_right,
        sdl.SDLK_UP => if (mods & sdl.KMOD_ALT != 0) .resize_up else .focus_up,
        sdl.SDLK_DOWN => if (mods & sdl.KMOD_ALT != 0) .resize_down else .focus_down,
        sdl.SDLK_PAGEUP => .prev_prompt,
        sdl.SDLK_PAGEDOWN => .next_prompt,
        sdl.SDLK_Y => .toggle_theme,
        sdl.SDLK_L => .toggle_highlight,
        sdl.SDLK_LEFTBRACKET => .prev_tab,
        sdl.SDLK_RIGHTBRACKET => .next_tab,
        sdl.SDLK_EQUALS => .zoom_in,
        sdl.SDLK_MINUS => .zoom_out,
        sdl.SDLK_0 => .zoom_reset,
        sdl.SDLK_1...sdl.SDLK_9 => .{ .select_tab = key - sdl.SDLK_1 },
        else => null,
    };
}

/// Translates a key press into the bytes a terminal sends for it.
///
/// Returns null for keys that produce no bytes (modifiers, and printable keys,
/// which arrive as a TEXT_INPUT event instead so that dead keys, IME and
/// non-Latin layouts work).
/// The final letter of the CSI a cursor-ish key carries its modifiers on, or
/// null for a key that has no such form.
fn cursorFinal(key: u32) ?u8 {
    return switch (key) {
        sdl.SDLK_UP => 'A',
        sdl.SDLK_DOWN => 'B',
        sdl.SDLK_RIGHT => 'C',
        sdl.SDLK_LEFT => 'D',
        sdl.SDLK_END => 'F',
        sdl.SDLK_HOME => 'H',
        else => null,
    };
}

pub const PendingKey = struct {
    key: u32,
    mods: u16,
    repeat: bool = false,
};

fn isModifierKey(key: u32) bool {
    return switch (key) {
        sdl.SDLK_LCTRL,
        sdl.SDLK_LSHIFT,
        sdl.SDLK_LALT,
        sdl.SDLK_LGUI,
        sdl.SDLK_RCTRL,
        sdl.SDLK_RSHIFT,
        sdl.SDLK_RALT,
        sdl.SDLK_RGUI,
        => true,
        else => false,
    };
}

fn kittyModBits(mods: u16) u8 {
    return @as(u8, if (mods & sdl.KMOD_SHIFT != 0) 1 else 0) |
        @as(u8, if (mods & sdl.KMOD_ALT != 0) 2 else 0) |
        @as(u8, if (mods & sdl.KMOD_CTRL != 0) 4 else 0) |
        @as(u8, if (mods & sdl.KMOD_GUI != 0) 8 else 0);
}

/// Encodes a key press honouring Kitty Keyboard Protocol `CSI u` flags when
/// requested by the active program, falling back to legacy `encodeKey` when
/// `flags == 0`. Plain/Shift printable keys return `null` so `onTextInput`
/// encodes them with their OS-translated UTF-8 text (shifted codepoints,
/// non-Latin layouts and flag-16 associated text).
pub fn encodeKeyKitty(key: u32, mods: u16, flags: u8, repeat: bool, buf: []u8) ?[]const u8 {
    if (flags == 0) return encodeKey(key, mods, buf);

    const alt = mods & sdl.KMOD_ALT != 0;
    const ctrl = mods & sdl.KMOD_CTRL != 0;
    const super = mods & sdl.KMOD_GUI != 0;
    const mod_bits = kittyModBits(mods);
    const mod_param: u8 = 1 + mod_bits;
    const report_events = (flags & 2) != 0;
    const report_all = (flags & 8) != 0;
    const ev_repeat = report_events and repeat;

    // Escape is always disambiguated as `CSI 27 u` once flag 1 or 8 is active.
    if (key == sdl.SDLK_ESCAPE) {
        if (ev_repeat) return std.mem.print(buf, "\x1b[27;{d}:2u", .{mod_param}) catch null;
        return if (mod_bits == 0)
            std.mem.print(buf, "\x1b[27u", .{}) catch null
        else
            std.mem.print(buf, "\x1b[27;{d}u", .{mod_param}) catch null;
    }

    // Enter, Tab and Backspace emit CSI u whenever modified (e.g. Shift+Enter)
    // or when "report all keys as escape codes" (flag 8) is set.
    const special_cp: ?u32 = switch (key) {
        sdl.SDLK_RETURN => 13,
        sdl.SDLK_TAB => 9,
        sdl.SDLK_BACKSPACE => 127,
        else => null,
    };
    if (special_cp) |cp| {
        if (mod_bits != 0 or ev_repeat) {
            return if (ev_repeat)
                std.mem.print(buf, "\x1b[{d};{d}:2u", .{ cp, mod_param }) catch null
            else
                std.mem.print(buf, "\x1b[{d};{d}u", .{ cp, mod_param }) catch null;
        }
        if (report_all) {
            return std.mem.print(buf, "\x1b[{d}u", .{cp}) catch null;
        }
        return encodeKey(key, mods, buf);
    }

    // Disambiguate Ctrl/Alt/Super + ASCII printable (e.g. Ctrl+I -> CSI 105;5u,
    // distinct from Tab; Ctrl+M -> CSI 109;5u, distinct from Enter). Plain and
    // Shift-only printable keys stay `null` so `onTextInput` supplies the real
    // shifted/localized character and flag-16 associated text.
    if (key >= 0x20 and key < 0x7f) {
        if (ctrl or alt or super) {
            return if (ev_repeat)
                std.mem.print(buf, "\x1b[{d};{d}:2u", .{ key, mod_param }) catch null
            else
                std.mem.print(buf, "\x1b[{d};{d}u", .{ key, mod_param }) catch null;
        }
        return null;
    }

    // Cursor / Home / End with any modifier (or repeat) carry Kitty parameters.
    if (mod_bits != 0 or ev_repeat) {
        if (cursorFinal(key)) |final| {
            return if (ev_repeat)
                std.mem.print(buf, "\x1b[1;{d}:2{c}", .{ mod_param, final }) catch null
            else
                std.mem.print(buf, "\x1b[1;{d}{c}", .{ mod_param, final }) catch null;
        }
        const tilde_num: ?u32 = switch (key) {
            sdl.SDLK_INSERT => 2,
            sdl.SDLK_DELETE => 3,
            sdl.SDLK_PAGEUP => 5,
            sdl.SDLK_PAGEDOWN => 6,
            else => null,
        };
        if (tilde_num) |num| {
            return if (ev_repeat)
                std.mem.print(buf, "\x1b[{d};{d}:2~", .{ num, mod_param }) catch null
            else
                std.mem.print(buf, "\x1b[{d};{d}~", .{ num, mod_param }) catch null;
        }
    }

    return encodeKey(key, mods, buf);
}

/// Encodes `TEXT_INPUT` UTF-8 text as a Kitty Keyboard Protocol `CSI u`
/// sequence when flag 8 ("report all keys as escape codes") is enabled,
/// attaching shifted alternate keys (flag 4), repeat state (flag 2), and
/// associated text codepoints (flag 16). Zero heap allocations.
pub fn encodeTextKitty(text: []const u8, pending: ?PendingKey, flags: u8, buf: []u8) []const u8 {
    if (text.len == 0) return text;
    var view = std.unicode.Utf8View.init(text) catch return text;
    var it = view.iterator();
    var cps: [16]u21 = undefined;
    var cp_len: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp_len >= cps.len) break;
        cps[cp_len] = cp;
        cp_len += 1;
    }
    if (cp_len == 0) return text;

    const mods: u16 = if (pending) |p| p.mods else 0;
    const repeat = if (pending) |p| p.repeat else false;
    const shift = mods & sdl.KMOD_SHIFT != 0;
    const mod_bits = kittyModBits(mods);
    const mod_param: u8 = 1 + mod_bits;
    const report_events = (flags & 2) != 0;
    const report_alt = (flags & 4) != 0;
    const report_text = (flags & 16) != 0;
    const ev_repeat = report_events and repeat;

    var base_cp: u32 = cps[0];
    var shifted_cp: ?u32 = null;
    if (pending) |p| {
        if (cp_len == 1 and p.key >= 0x20 and p.key < 0x110000 and shift and p.key != cps[0]) {
            base_cp = p.key;
            shifted_cp = cps[0];
        }
    }

    var n: usize = 0;
    n += (std.mem.print(buf[n..], "\x1b[{d}", .{base_cp}) catch return text).len;
    if (report_alt) {
        if (shifted_cp) |sc| {
            n += (std.mem.print(buf[n..], ":{d}", .{sc}) catch return text).len;
        }
    }
    const need_mod = mod_bits != 0 or ev_repeat or report_text;
    if (need_mod) {
        if (ev_repeat) {
            n += (std.mem.print(buf[n..], ";{d}:2", .{mod_param}) catch return text).len;
        } else {
            n += (std.mem.print(buf[n..], ";{d}", .{mod_param}) catch return text).len;
        }
    }
    if (report_text) {
        for (cps[0..cp_len], 0..) |cp, i| {
            const sep: u8 = if (i == 0) ';' else ':';
            n += (std.mem.print(buf[n..], "{c}{d}", .{ sep, cp }) catch return text).len;
        }
    }
    if (n >= buf.len) return text;
    buf[n] = 'u';
    n += 1;
    return buf[0..n];
}

pub fn encodeKey(key: u32, mods: u16, buf: []u8) ?[]const u8 {
    const ctrl = mods & sdl.KMOD_CTRL != 0;
    const alt = mods & sdl.KMOD_ALT != 0;
    const shift = mods & sdl.KMOD_SHIFT != 0;

    // An arrow, Home or End held with Control or Shift carries that in the
    // sequence itself: `\x1b[1;5C` is control and the right arrow, which is
    // how a shell is told to step a word rather than a character. These
    // arrived bare before, so holding a modifier did nothing whatever.
    //
    // Alt is left as it was, an ESC prefix on the plain sequence: shells have
    // been reading that form as Meta for decades, and the tests below pin it.
    if (!alt and (ctrl or shift)) {
        if (cursorFinal(key)) |final| {
            // 1 plus a bit each for shift, alt and control, as every terminal
            // that speaks this spells it.
            const code: u8 = 1 + @as(u8, if (shift) 1 else 0) + @as(u8, if (ctrl) 4 else 0);
            return std.mem.print(buf, "\x1b[1;{d}{c}", .{ code, final }) catch null;
        }
    }

    var n: usize = 0;

    // Meta is sent as an ESC prefix, the convention every shell understands.
    if (alt) {
        buf[n] = 0x1b;
        n += 1;
    }

    if (ctrl) {
        const code: ?u8 = switch (key) {
            sdl.SDLK_A...sdl.SDLK_Z => @intCast(key - sdl.SDLK_A + 1),
            sdl.SDLK_SPACE, sdl.SDLK_2 => 0, // NUL
            sdl.SDLK_LEFTBRACKET, sdl.SDLK_3 => 27,
            sdl.SDLK_BACKSLASH, sdl.SDLK_4 => 28,
            sdl.SDLK_RIGHTBRACKET, sdl.SDLK_5 => 29,
            sdl.SDLK_6, sdl.SDLK_GRAVE => 30,
            sdl.SDLK_7, sdl.SDLK_MINUS => 31,
            sdl.SDLK_8 => 0x7f,
            else => null,
        };
        if (code) |c| {
            buf[n] = c;
            n += 1;
            return buf[0..n];
        }
    }

    const seq: []const u8 = switch (key) {
        sdl.SDLK_RETURN => "\r",
        sdl.SDLK_BACKSPACE => "\x7f",
        sdl.SDLK_TAB => "\t",
        sdl.SDLK_ESCAPE => "\x1b",
        sdl.SDLK_UP => "\x1b[A",
        sdl.SDLK_DOWN => "\x1b[B",
        sdl.SDLK_RIGHT => "\x1b[C",
        sdl.SDLK_LEFT => "\x1b[D",
        sdl.SDLK_HOME => "\x1b[H",
        sdl.SDLK_END => "\x1b[F",
        sdl.SDLK_PAGEUP => "\x1b[5~",
        sdl.SDLK_PAGEDOWN => "\x1b[6~",
        sdl.SDLK_INSERT => "\x1b[2~",
        sdl.SDLK_DELETE => "\x1b[3~",
        // F1-F4 are SS3-encoded; F5 upwards use CSI with a number.
        sdl.SDLK_F1 => "\x1bOP",
        sdl.SDLK_F2 => "\x1bOQ",
        sdl.SDLK_F3 => "\x1bOR",
        sdl.SDLK_F4 => "\x1bOS",
        sdl.SDLK_F5 => "\x1b[15~",
        sdl.SDLK_F6 => "\x1b[17~",
        sdl.SDLK_F7 => "\x1b[18~",
        sdl.SDLK_F8 => "\x1b[19~",
        sdl.SDLK_F9 => "\x1b[20~",
        sdl.SDLK_F10 => "\x1b[21~",
        sdl.SDLK_F11 => "\x1b[23~",
        sdl.SDLK_F12 => "\x1b[24~",
        else => {
            // Alt plus a printable key: TEXT_INPUT cannot carry the ESC, so
            // the byte is emitted here instead.
            if (alt and key >= 0x20 and key < 0x7f) {
                buf[n] = @intCast(key);
                n += 1;
                return buf[0..n];
            }
            return null;
        },
    };

    if (n + seq.len > buf.len) return null;
    @memcpy(buf[n..][0..seq.len], seq);
    return buf[0 .. n + seq.len];
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

fn expectKey(key: u32, mods: u16, expected: []const u8) !void {
    var buf: [16]u8 = undefined;
    const out = encodeKey(key, mods, &buf) orelse return error.NoBytes;
    try testing.expectEqualSlices(u8, expected, out);
}

test "the glyph set follows the display's density" {
    try testing.expectEqual(@as(u32, 1), App.atlasScaleFor(1.0));
    try testing.expectEqual(@as(u32, 2), App.atlasScaleFor(2.0));
    try testing.expectEqual(@as(u32, 3), App.atlasScaleFor(3.0));
    // A fractional density has no set of its own; the nearer one reads better
    // than the smaller one.
    try testing.expectEqual(@as(u32, 1), App.atlasScaleFor(1.25));
    try testing.expectEqual(@as(u32, 2), App.atlasScaleFor(1.5));
    try testing.expectEqual(@as(u32, 2), App.atlasScaleFor(1.75));
}

test "a nonsense density still yields a usable glyph set" {
    // Whatever the window reports -- including on a backend that has nothing
    // to say -- there has to be a set to bake.
    try testing.expectEqual(@as(u32, 1), App.atlasScaleFor(0));
    try testing.expectEqual(@as(u32, 1), App.atlasScaleFor(-2));
    try testing.expectEqual(@as(u32, 1), App.atlasScaleFor(std.math.nan(f32)));
    try testing.expectEqual(@as(u32, 8), App.atlasScaleFor(std.math.inf(f32)));
    try testing.expectEqual(@as(u32, 8), App.atlasScaleFor(64));
}

test "a modifier held on its own sends nothing and claims nothing" {
    // The press that begins every shortcut. It used to fall through to the end
    // of `onKeyDown`, where the view jumped back to the prompt and the
    // selection was dropped -- so Cmd+C, a fraction of a second later, found
    // nothing to copy. Producing no bytes is what now keeps that press from
    // touching either.
    var buf: [16]u8 = undefined;
    const bare = [_]struct { key: u32, mods: u16 }{
        .{ .key = sdl.SDLK_LGUI, .mods = sdl.KMOD_LGUI },
        .{ .key = sdl.SDLK_RGUI, .mods = sdl.KMOD_RGUI },
        .{ .key = sdl.SDLK_LCTRL, .mods = sdl.KMOD_LCTRL },
        .{ .key = sdl.SDLK_RCTRL, .mods = sdl.KMOD_RCTRL },
        .{ .key = sdl.SDLK_LSHIFT, .mods = sdl.KMOD_LSHIFT },
        .{ .key = sdl.SDLK_RSHIFT, .mods = sdl.KMOD_RSHIFT },
        .{ .key = sdl.SDLK_LALT, .mods = sdl.KMOD_LALT },
        .{ .key = sdl.SDLK_RALT, .mods = sdl.KMOD_RALT },
        // And the same keys as the second half of a combination.
        .{ .key = sdl.SDLK_LSHIFT, .mods = sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT },
        .{ .key = sdl.SDLK_LCTRL, .mods = sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT },
    };
    for (bare) |b| {
        try testing.expect(encodeKey(b.key, b.mods, &buf) == null);
        // Nor is a modifier ever mistaken for a command of ztabb's own.
        try testing.expect(shortcutFor(b.key, b.mods) == null);
    }
}

test "the copy and paste shortcuts are reachable in both spellings" {
    // Command on macOS, Ctrl+Shift everywhere else -- and on macOS too, since
    // the platform claims some Command combinations for itself.
    for ([_]u16{ sdl.KMOD_LGUI, sdl.KMOD_RGUI, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT }) |mods| {
        try testing.expectEqual(Action.copy_line, shortcutFor(sdl.SDLK_C, mods).?);
        try testing.expectEqual(Action.paste, shortcutFor(sdl.SDLK_V, mods).?);
    }
    // Plain Ctrl+C stays the interrupt; the shell needs it.
    try testing.expect(shortcutFor(sdl.SDLK_C, sdl.KMOD_LCTRL) == null);
    var buf: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, "\x03", encodeKey(sdl.SDLK_C, sdl.KMOD_LCTRL, &buf).?);
}

test "an arrow held with control or shift carries the modifier" {
    // Bare arrows step a character; the modified forms are how a shell is told
    // to step a word, or to extend a selection. They used to arrive bare, so
    // Ctrl and the left arrow did exactly what the left arrow did.
    try expectKey(sdl.SDLK_LEFT, sdl.KMOD_LCTRL, "\x1b[1;5D");
    try expectKey(sdl.SDLK_RIGHT, sdl.KMOD_RCTRL, "\x1b[1;5C");
    try expectKey(sdl.SDLK_UP, sdl.KMOD_LCTRL, "\x1b[1;5A");
    try expectKey(sdl.SDLK_DOWN, sdl.KMOD_LCTRL, "\x1b[1;5B");
    try expectKey(sdl.SDLK_HOME, sdl.KMOD_LCTRL, "\x1b[1;5H");
    try expectKey(sdl.SDLK_END, sdl.KMOD_LCTRL, "\x1b[1;5F");

    try expectKey(sdl.SDLK_LEFT, sdl.KMOD_LSHIFT, "\x1b[1;2D");
    try expectKey(sdl.SDLK_RIGHT, sdl.KMOD_RSHIFT, "\x1b[1;2C");

    // Both together, which is 1 + 1 + 4.
    try expectKey(sdl.SDLK_LEFT, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT, "\x1b[1;6D");
}

test "a bare arrow is still bare, and Alt still means Meta" {
    // The modified forms must not leak into the unmodified ones, and the ESC
    // prefix Alt has always used is what shells read as Meta.
    try expectKey(sdl.SDLK_LEFT, 0, "\x1b[D");
    try expectKey(sdl.SDLK_RIGHT, 0, "\x1b[C");
    try expectKey(sdl.SDLK_HOME, 0, "\x1b[H");
    try expectKey(sdl.SDLK_END, 0, "\x1b[F");
    try expectKey(sdl.SDLK_LEFT, sdl.KMOD_RALT, "\x1b\x1b[D");
}

test "no plain letter or digit is stolen from the shell" {
    // A single mis-mapped key silently stops that character from ever being
    // typed, so check the whole printable range rather than a sample.
    var buf: [16]u8 = undefined;
    var key: u32 = 0x20;
    while (key <= 0x7e) : (key += 1) {
        if (key == sdl.SDLK_SPACE) continue; // handled below
        try testing.expect(shortcutFor(key, 0) == null);
        if (encodeKey(key, 0, &buf)) |bytes| {
            std.debug.print("key 0x{X} ('{c}') wrongly encoded as {any}\n", .{ key, @as(u8, @intCast(key)), bytes });
            return error.PrintableKeyStolen;
        }
    }
}

test "every letter reaches the shell as text" {
    var buf: [16]u8 = undefined;
    for ("abcdefghijklmnopqrstuvwxyz") |c| {
        try testing.expect(encodeKey(c, 0, &buf) == null); // left to TEXT_INPUT
        try testing.expect(shortcutFor(c, 0) == null);
        try testing.expect(shortcutFor(c, sdl.KMOD_LSHIFT) == null);
        // Ctrl must still produce the control code.
        const ctrl = encodeKey(c, sdl.KMOD_LCTRL, &buf).?;
        try testing.expectEqual(@as(u8, @intCast(c - 'a' + 1)), ctrl[0]);
    }
}

test "printable keys produce no bytes and are left to TEXT_INPUT" {
    // Encoding them here as well as in onTextInput is what made every typed
    // character appear twice.
    var buf: [16]u8 = undefined;
    try testing.expect(encodeKey('a', 0, &buf) == null);
    try testing.expect(encodeKey('Z', 0, &buf) == null);
    try testing.expect(encodeKey(sdl.SDLK_1, 0, &buf) == null);
    try testing.expect(encodeKey(sdl.SDLK_SPACE, 0, &buf) == null);
}

test "control keys map to their ASCII codes" {
    try expectKey(sdl.SDLK_A, sdl.KMOD_LCTRL, "\x01");
    try expectKey(sdl.SDLK_C, sdl.KMOD_LCTRL, "\x03");
    try expectKey(sdl.SDLK_Z, sdl.KMOD_RCTRL, "\x1a");
    try expectKey(sdl.SDLK_SPACE, sdl.KMOD_LCTRL, "\x00");
}

test "the control punctuation codes are the standard ones" {
    // Ctrl+] is 29, not 30: the original table was off by one here and mapped
    // Ctrl+- and Ctrl+= to unrelated codes.
    try expectKey(sdl.SDLK_LEFTBRACKET, sdl.KMOD_LCTRL, "\x1b");
    try expectKey(sdl.SDLK_BACKSLASH, sdl.KMOD_LCTRL, "\x1c");
    try expectKey(sdl.SDLK_RIGHTBRACKET, sdl.KMOD_LCTRL, "\x1d");
    try expectKey(sdl.SDLK_GRAVE, sdl.KMOD_LCTRL, "\x1e");
    try expectKey(sdl.SDLK_MINUS, sdl.KMOD_LCTRL, "\x1f");
}

test "editing and navigation keys" {
    try expectKey(sdl.SDLK_RETURN, 0, "\r");
    try expectKey(sdl.SDLK_BACKSPACE, 0, "\x7f");
    try expectKey(sdl.SDLK_TAB, 0, "\t");
    try expectKey(sdl.SDLK_ESCAPE, 0, "\x1b");
    try expectKey(sdl.SDLK_UP, 0, "\x1b[A");
    try expectKey(sdl.SDLK_DOWN, 0, "\x1b[B");
    try expectKey(sdl.SDLK_RIGHT, 0, "\x1b[C");
    try expectKey(sdl.SDLK_LEFT, 0, "\x1b[D");
    try expectKey(sdl.SDLK_HOME, 0, "\x1b[H");
    try expectKey(sdl.SDLK_END, 0, "\x1b[F");
    try expectKey(sdl.SDLK_PAGEUP, 0, "\x1b[5~");
    try expectKey(sdl.SDLK_PAGEDOWN, 0, "\x1b[6~");
    try expectKey(sdl.SDLK_DELETE, 0, "\x1b[3~");
    try expectKey(sdl.SDLK_INSERT, 0, "\x1b[2~");
}

test "function keys use the xterm encodings" {
    // F1-F4 are SS3 sequences; the old code emitted `ESC [ 1 ~` variants for
    // all of them, and F9-F12 all collapsed onto the same bytes.
    try expectKey(sdl.SDLK_F1, 0, "\x1bOP");
    try expectKey(sdl.SDLK_F4, 0, "\x1bOS");
    try expectKey(sdl.SDLK_F5, 0, "\x1b[15~");
    try expectKey(sdl.SDLK_F9, 0, "\x1b[20~");
    try expectKey(sdl.SDLK_F10, 0, "\x1b[21~");
    try expectKey(sdl.SDLK_F11, 0, "\x1b[23~");
    try expectKey(sdl.SDLK_F12, 0, "\x1b[24~");
}

test "every function key encodes to a distinct sequence" {
    const keys = [_]u32{
        sdl.SDLK_F1, sdl.SDLK_F2,  sdl.SDLK_F3,  sdl.SDLK_F4,
        sdl.SDLK_F5, sdl.SDLK_F6,  sdl.SDLK_F7,  sdl.SDLK_F8,
        sdl.SDLK_F9, sdl.SDLK_F10, sdl.SDLK_F11, sdl.SDLK_F12,
    };
    var seen: [keys.len][16]u8 = undefined;
    var lens: [keys.len]usize = undefined;
    for (keys, 0..) |k, i| {
        const out = encodeKey(k, 0, &seen[i]).?;
        lens[i] = out.len;
    }
    for (0..keys.len) |i| {
        for (i + 1..keys.len) |j| {
            try testing.expect(!std.mem.eql(u8, seen[i][0..lens[i]], seen[j][0..lens[j]]));
        }
    }
}

test "alt prefixes the sequence with ESC" {
    try expectKey(sdl.SDLK_RETURN, sdl.KMOD_LALT, "\x1b\r");
    try expectKey('b', sdl.KMOD_LALT, "\x1bb");
    try expectKey(sdl.SDLK_LEFT, sdl.KMOD_RALT, "\x1b\x1b[D");
}

test "ctrl-alt combines the ESC prefix with the control code" {
    try expectKey(sdl.SDLK_A, sdl.KMOD_LCTRL | sdl.KMOD_LALT, "\x1b\x01");
}

test "unmapped keys produce nothing" {
    var buf: [16]u8 = undefined;
    try testing.expect(encodeKey(sdl.SDLK_CAPSLOCK, 0, &buf) == null);
    try testing.expect(encodeKey(sdl.SDLK_F13, 0, &buf) == null);
}

test "ctrl with a key that has no control code falls back to the plain sequence" {
    // Keys with no control byte and no modified form send what they always
    // send. The arrows used to be listed here too, and are not any longer:
    // they carry the modifier now, which is the whole point of the form.
    try expectKey(sdl.SDLK_F1, sdl.KMOD_LCTRL, "\x1bOP");
    try expectKey(sdl.SDLK_F5, sdl.KMOD_LCTRL, "\x1b[15~");
    try expectKey(sdl.SDLK_PAGEUP, sdl.KMOD_LCTRL, "\x1b[5~");
    try expectKey(sdl.SDLK_DELETE, sdl.KMOD_LCTRL, "\x1b[3~");
}

test "encodeKey never writes past a short buffer" {
    var buf: [2]u8 = undefined;
    // "\x1b[5~" needs four bytes.
    try testing.expect(encodeKey(sdl.SDLK_PAGEUP, 0, &buf) == null);
}

test "a key that sends no text does not swallow the next character" {
    // The reported symptom: after Enter (or any special key) the next
    // character typed was dropped and had to be pressed again.
    var gate = TextGate{};

    gate.keyPressed(); // Enter
    gate.claim(); // the key handler wrote "\r"
    // No TEXT_INPUT follows Enter.

    gate.keyPressed(); // 'a'
    try testing.expect(!gate.consumeText()); // its TEXT_INPUT must get through
}

test "a key that sends its own bytes swallows exactly one text event" {
    var gate = TextGate{};
    gate.keyPressed();
    gate.claim();
    try testing.expect(gate.consumeText()); // duplicate, dropped
    try testing.expect(!gate.consumeText()); // nothing left to drop
}

test "a plain printable key leaves its text event alone" {
    var gate = TextGate{};
    gate.keyPressed(); // encodeKey returns null, nothing claimed
    try testing.expect(!gate.consumeText());
}

test "a long run of special keys never eats a character" {
    var gate = TextGate{};
    for (0..100) |i| {
        gate.keyPressed();
        if (i % 3 != 0) gate.claim(); // arrows, Enter, Ctrl+C ...
        if (i % 3 == 0) {
            // a printable key: its text must always reach the shell
            try testing.expect(!gate.consumeText());
        }
    }
}

test "the app modifier does not steal plain Ctrl from the shell" {
    // Ctrl+C must reach the shell, so it cannot also be an app shortcut.
    try testing.expect(!isAppMod(sdl.KMOD_LCTRL));
    try testing.expect(!isAppMod(sdl.KMOD_RCTRL));
    try testing.expect(!isAppMod(sdl.KMOD_LALT));
    try testing.expect(!isAppMod(0));

    try testing.expect(isAppMod(sdl.KMOD_LGUI));
    try testing.expect(isAppMod(sdl.KMOD_RGUI));
    try testing.expect(isAppMod(sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT));
    try testing.expect(isAppMod(sdl.KMOD_RCTRL | sdl.KMOD_RSHIFT));
}

test "a new tab has a keyboard shortcut under either modifier" {
    try testing.expectEqual(Action.new_tab, shortcutFor(sdl.SDLK_T, sdl.KMOD_LGUI).?);
    try testing.expectEqual(Action.new_tab, shortcutFor(sdl.SDLK_N, sdl.KMOD_LGUI).?);
    // The Ctrl+Shift form matters where the window manager claims Command.
    try testing.expectEqual(
        Action.new_tab,
        shortcutFor(sdl.SDLK_T, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT).?,
    );
}

test "shortcuts without the app modifier belong to the shell" {
    try testing.expect(shortcutFor(sdl.SDLK_T, 0) == null);
    try testing.expect(shortcutFor(sdl.SDLK_T, sdl.KMOD_LCTRL) == null);
    try testing.expect(shortcutFor(sdl.SDLK_C, sdl.KMOD_LCTRL) == null);
    try testing.expect(shortcutFor(sdl.SDLK_W, sdl.KMOD_LCTRL) == null);
}

test "panes are split, closed and moved between" {
    const gui = sdl.KMOD_LGUI;
    try testing.expectEqual(Action.split_right, shortcutFor(sdl.SDLK_D, gui).?);
    try testing.expectEqual(Action.split_down, shortcutFor(sdl.SDLK_E, gui).?);
    try testing.expectEqual(Action.close_pane, shortcutFor(sdl.SDLK_W, gui).?);
    try testing.expectEqual(Action.focus_left, shortcutFor(sdl.SDLK_LEFT, gui).?);
    try testing.expectEqual(Action.focus_right, shortcutFor(sdl.SDLK_RIGHT, gui).?);
    try testing.expectEqual(Action.focus_up, shortcutFor(sdl.SDLK_UP, gui).?);
    try testing.expectEqual(Action.focus_down, shortcutFor(sdl.SDLK_DOWN, gui).?);
}

test "an arrow without the app modifier still reaches the shell" {
    // Focus keys must not cost the shell its own cursor movement.
    try testing.expect(shortcutFor(sdl.SDLK_LEFT, 0) == null);
    try expectKey(sdl.SDLK_LEFT, 0, "\x1b[D");
    try expectKey(sdl.SDLK_UP, 0, "\x1b[A");
}

test "the tab and window shortcuts map as documented" {
    const gui = sdl.KMOD_LGUI;
    try testing.expectEqual(Action.close_pane, shortcutFor(sdl.SDLK_W, gui).?);
    try testing.expectEqual(Action.ssh_picker, shortcutFor(sdl.SDLK_S, gui).?);
    try testing.expectEqual(Action.paste, shortcutFor(sdl.SDLK_V, gui).?);
    try testing.expectEqual(Action.copy_line, shortcutFor(sdl.SDLK_C, gui).?);
    try testing.expectEqual(Action.prev_tab, shortcutFor(sdl.SDLK_LEFTBRACKET, gui).?);
    try testing.expectEqual(Action.next_tab, shortcutFor(sdl.SDLK_RIGHTBRACKET, gui).?);
    try testing.expectEqual(Action.zoom_in, shortcutFor(sdl.SDLK_EQUALS, gui).?);
    try testing.expectEqual(Action.zoom_out, shortcutFor(sdl.SDLK_MINUS, gui).?);
    try testing.expectEqual(Action.zoom_reset, shortcutFor(sdl.SDLK_0, gui).?);
    try testing.expect(shortcutFor(sdl.SDLK_Z, gui) == null);
}

test "the toggles work under both forms of the app modifier" {
    // A Shift variant would be unreachable under the Ctrl+Shift form, so each
    // toggle owns a key of its own.
    for ([_]u16{ sdl.KMOD_LGUI, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT }) |mods| {
        try testing.expectEqual(Action.toggle_theme, shortcutFor(sdl.SDLK_Y, mods).?);
        try testing.expectEqual(Action.toggle_highlight, shortcutFor(sdl.SDLK_L, mods).?);
        try testing.expectEqual(Action.new_tab, shortcutFor(sdl.SDLK_T, mods).?);
        try testing.expectEqual(Action.close_pane, shortcutFor(sdl.SDLK_W, mods).?);
    }
}

test "no binding depends on Shift" {
    // Every shortcut must resolve the same way with and without Shift held.
    const keys = [_]u32{
        sdl.SDLK_T, sdl.SDLK_N, sdl.SDLK_W,           sdl.SDLK_S,
        sdl.SDLK_V, sdl.SDLK_C, sdl.SDLK_D,           sdl.SDLK_L,
        sdl.SDLK_0, sdl.SDLK_1, sdl.SDLK_EQUALS,      sdl.SDLK_MINUS,
        sdl.SDLK_9, sdl.SDLK_A, sdl.SDLK_LEFTBRACKET, sdl.SDLK_RIGHTBRACKET,
        sdl.SDLK_E, sdl.SDLK_Y, sdl.SDLK_LEFT,        sdl.SDLK_UP,
    };
    for (keys) |k| {
        const plain = shortcutFor(k, sdl.KMOD_LGUI);
        const shifted = shortcutFor(k, sdl.KMOD_LGUI | sdl.KMOD_LSHIFT);
        try testing.expectEqual(plain == null, shifted == null);
        if (plain) |p| try testing.expectEqual(std.meta.activeTag(p), std.meta.activeTag(shifted.?));
    }
}

test "the digits select tabs one-based" {
    const gui = sdl.KMOD_LGUI;
    try testing.expectEqual(@as(usize, 0), shortcutFor(sdl.SDLK_1, gui).?.select_tab);
    try testing.expectEqual(@as(usize, 4), shortcutFor('5', gui).?.select_tab);
    try testing.expectEqual(@as(usize, 8), shortcutFor(sdl.SDLK_9, gui).?.select_tab);
}

test "a motion event names the lowest button it is holding" {
    try testing.expectEqual(@as(?u8, null), App.heldButton(0));
    try testing.expectEqual(@as(?u8, 0), App.heldButton(sdl.BUTTON_LMASK));
    try testing.expectEqual(@as(?u8, 1), App.heldButton(sdl.BUTTON_MMASK));
    try testing.expectEqual(@as(?u8, 2), App.heldButton(sdl.BUTTON_RMASK));
    // Several at once: a report carries one, and left wins.
    try testing.expectEqual(
        @as(?u8, 0),
        App.heldButton(sdl.BUTTON_LMASK | sdl.BUTTON_RMASK),
    );
}

test "Shift is what reaches the selection while a program holds the mouse" {
    const chrome: f32 = 40;
    const in_terminal: f32 = 100;

    // Nothing asked for the mouse: a press is always ztabb's to select with.
    try testing.expect(!App.mouseGoesToProgram(in_terminal, chrome, false, false));
    try testing.expect(!App.mouseGoesToProgram(in_terminal, chrome, false, true));

    // Something did: the press is its business...
    try testing.expect(App.mouseGoesToProgram(in_terminal, chrome, true, false));
    // ...unless Shift is held, which is the only way to copy anything off the
    // screen while such a program is running.
    try testing.expect(!App.mouseGoesToProgram(in_terminal, chrome, true, true));

    // The window's own chrome is never the program's, whatever it asked for.
    try testing.expect(!App.mouseGoesToProgram(chrome - 1, chrome, true, false));
    try testing.expect(!App.mouseGoesToProgram(0, chrome, true, false));
}

test "multiline paste guard triggers only outside bracketed paste mode" {
    try testing.expect(needsPasteGuard("echo a\necho b", false));
    try testing.expect(needsPasteGuard("echo a\r", false));
    try testing.expect(!needsPasteGuard("single line", false));
    try testing.expect(!needsPasteGuard("echo a\necho b", true));
}

test "encodeKeyKitty disambiguates Shift+Enter, Ctrl+I, Ctrl+M and Escape" {
    var buf: [32]u8 = undefined;
    // Flag 0 preserves legacy encoding.
    try testing.expectEqualStrings("\r", encodeKeyKitty(sdl.SDLK_RETURN, sdl.KMOD_LSHIFT, 0, false, &buf).?);
    try testing.expectEqualStrings("\x1b", encodeKeyKitty(sdl.SDLK_ESCAPE, 0, 0, false, &buf).?);

    // Flag 1 disambiguates Escape, Shift+Enter, Ctrl+I (105) vs Tab (9), Ctrl+M (109).
    try testing.expectEqualStrings("\x1b[27u", encodeKeyKitty(sdl.SDLK_ESCAPE, 0, 1, false, &buf).?);
    try testing.expectEqualStrings("\x1b[13;2u", encodeKeyKitty(sdl.SDLK_RETURN, sdl.KMOD_LSHIFT, 1, false, &buf).?);
    try testing.expectEqualStrings("\r", encodeKeyKitty(sdl.SDLK_RETURN, 0, 1, false, &buf).?);
    try testing.expectEqualStrings("\x1b[105;5u", encodeKeyKitty(0x69, sdl.KMOD_LCTRL, 1, false, &buf).?); // Ctrl+I
    try testing.expectEqualStrings("\x1b[109;5u", encodeKeyKitty(0x6d, sdl.KMOD_LCTRL, 1, false, &buf).?); // Ctrl+M
    try testing.expectEqualStrings("\x1b[9;2u", encodeKeyKitty(sdl.SDLK_TAB, sdl.KMOD_LSHIFT, 1, false, &buf).?);
    // Printable keys without Ctrl/Alt/Super defer to TEXT_INPUT even under flag 29
    // so shifted punctuation (`:`) and associated text (flag 16) are preserved.
    try testing.expect(encodeKeyKitty(sdl.SDLK_A, 0, 1, false, &buf) == null);
    try testing.expect(encodeKeyKitty(sdl.SDLK_A, 0, 29, false, &buf) == null);
    try testing.expect(encodeKeyKitty(';', sdl.KMOD_LSHIFT, 29, false, &buf) == null);
    try testing.expectEqualStrings("\x1b[13u", encodeKeyKitty(sdl.SDLK_RETURN, 0, 29, false, &buf).?);
}

test "encodeTextKitty emits alternate keys and associated text for libvaxis/zpeek (flags 29)" {
    var buf: [128]u8 = undefined;
    const vaxis_flags: u8 = 1 | 4 | 8 | 16; // 29

    // Plain ASCII 'a' includes associated text codepoint 97.
    try testing.expectEqualStrings(
        "\x1b[97;1;97u",
        encodeTextKitty("a", .{ .key = 'a', .mods = 0 }, vaxis_flags, &buf),
    );
    // Shift+; produces ':' with shifted alternate key 58 and associated text 58.
    try testing.expectEqualStrings(
        "\x1b[59:58;2;58u",
        encodeTextKitty(":", .{ .key = ';', .mods = sdl.KMOD_LSHIFT }, vaxis_flags, &buf),
    );
    // Shift+a produces 'A' with shifted alternate key 65 and associated text 65.
    try testing.expectEqualStrings(
        "\x1b[97:65;2;65u",
        encodeTextKitty("A", .{ .key = 'a', .mods = sdl.KMOD_LSHIFT }, vaxis_flags, &buf),
    );
    // Non-Latin UTF-8 (Cyrillic 'ф' = U+0444 = 1092) carries its text codepoint.
    try testing.expectEqualStrings(
        "\x1b[1092;1;1092u",
        encodeTextKitty("ф", .{ .key = 1092, .mods = 0 }, vaxis_flags, &buf),
    );
    // Repeat event with flag 2 set appends :2 to modifiers.
    try testing.expectEqualStrings(
        "\x1b[97;1:2;97u",
        encodeTextKitty("a", .{ .key = 'a', .mods = 0, .repeat = true }, vaxis_flags | 2, &buf),
    );
}

test "custom key bindings override defaults and free previous keys" {
    const cfg = config.parse(
        \\bind.clear_scrollback = k
        \\bind.find = g
        \\bind.ssh_picker = none
    );
    const b = cfg.bindingSlice();
    try testing.expectEqual(Action.clear_scrollback, shortcutForWithBindings(sdl.SDLK_K, sdl.KMOD_LGUI, b).?);
    try testing.expectEqual(Action.find, shortcutForWithBindings(sdl.SDLK_G, sdl.KMOD_LGUI, b).?);
    // Old default Cmd+F is freed once `find` is rebound to `g`.
    try testing.expect(shortcutForWithBindings(sdl.SDLK_F, sdl.KMOD_LGUI, b) == null);
    // Explicitly unbound Cmd+S no longer fires.
    try testing.expect(shortcutForWithBindings(sdl.SDLK_S, sdl.KMOD_LGUI, b) == null);
    // Unmentioned defaults keep working.
    try testing.expectEqual(Action.new_tab, shortcutForWithBindings(sdl.SDLK_T, sdl.KMOD_LGUI, b).?);
}

test "native pane shortcuts cover zoom and Alt+Arrow resize" {
    try testing.expectEqual(Action.zoom_pane, shortcutFor(sdl.SDLK_RETURN, sdl.KMOD_LGUI).?);
    try testing.expectEqual(Action.zoom_pane, shortcutFor(sdl.SDLK_RETURN, sdl.KMOD_LGUI | sdl.KMOD_LSHIFT).?);
    try testing.expectEqual(Action.zoom_pane, shortcutFor(sdl.SDLK_RETURN, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT).?);
    try testing.expectEqual(Action.resize_left, shortcutFor(sdl.SDLK_LEFT, sdl.KMOD_LGUI | sdl.KMOD_LALT).?);
    try testing.expectEqual(Action.resize_right, shortcutFor(sdl.SDLK_RIGHT, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT | sdl.KMOD_LALT).?);
    try testing.expectEqual(Action.resize_up, shortcutFor(sdl.SDLK_UP, sdl.KMOD_LGUI | sdl.KMOD_LALT).?);
    try testing.expectEqual(Action.resize_down, shortcutFor(sdl.SDLK_DOWN, sdl.KMOD_LGUI | sdl.KMOD_LALT).?);
}
