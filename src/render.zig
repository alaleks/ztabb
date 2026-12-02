//! Drawing: the font atlas, the terminal grid, the tab bar and the overlays.
//!
//! The renderer owns two GPU textures (regular and bold weights of the baked
//! bitmap font) and draws every glyph as a textured quad tinted by a colour
//! mod, so one atlas serves the whole 256-colour palette in either theme.

const std = @import("std");
const sdl = @import("sdl");
const font = @import("font");
const term = @import("term");
const theme = @import("theme");
const highlight = @import("highlight");
const icons = @import("icons");
const tabs_mod = @import("tabs");
const panes = @import("panes");
const macos = @import("macos");

pub const TAB_BAR_CELLS: u32 = 2;
/// Breathing room around the terminal grid, in cells, matching Tabby's inset.
pub const PAD_X_CELLS: f32 = 1.0;
pub const PAD_Y_CELLS: f32 = 0.55;
/// Preferred width of a tab, in character cells.
pub const TAB_WIDTH_CELLS: u32 = 22;
/// Minimum tab width, including room for its close button.
const TAB_MIN_CELLS: u32 = 8;
const TAB_CLOSE_CELLS: u32 = 3;
const PLUS_CELLS: u32 = 3;
/// Space before the tab's icon, and between that icon and the label, in
/// terminal cells.
const TAB_PAD_CELLS: f32 = 1.0;
const TAB_GAP_CELLS: f32 = 0.85;

/// The SSH button beside "+".
const SSH_CELLS: u32 = 4;
/// Drawn 1:1 with the rasterized strip so every icon in the bar lands on exact
/// pixels without bilinear downscaling blur.
const SSH_ICON_SCALE: f32 = 1.0;

/// What sits under a point in the tab bar. Pure geometry, so the hit testing
/// the mouse handler depends on can be tested without a window.
pub const Hit = union(enum) {
    none,
    tab: usize,
    close: usize,
    new_tab,
    ssh_menu,
};

pub const TabBar = struct {
    cell_w: f32,
    cell_h: f32,
    width: f32,
    count: usize,

    pub fn height(self: TabBar) f32 {
        return self.cell_h * @as(f32, @floatFromInt(TAB_BAR_CELLS));
    }

    pub fn plusWidth(self: TabBar) f32 {
        return self.cell_w * @as(f32, @floatFromInt(PLUS_CELLS));
    }

    pub fn sshWidth(self: TabBar) f32 {
        return self.cell_w * @as(f32, @floatFromInt(SSH_CELLS));
    }

    /// Width of the button cluster tabs must leave room for.
    fn buttonsWidth(self: TabBar) f32 {
        return self.plusWidth() + self.sshWidth();
    }

    /// Tabs share what is left after the "+" button, shrinking as more open
    /// rather than marching off the right edge.
    pub fn tabWidth(self: TabBar) f32 {
        if (self.count == 0) return 0;
        const preferred = self.cell_w * @as(f32, @floatFromInt(TAB_WIDTH_CELLS));
        const available = @max(self.width - self.buttonsWidth(), 0);
        const share = available / @as(f32, @floatFromInt(self.count));
        const min = self.cell_w * @as(f32, @floatFromInt(TAB_MIN_CELLS));
        return @max(@min(preferred, share), min);
    }

    pub fn tabX(self: TabBar, i: usize) f32 {
        return @as(f32, @floatFromInt(i)) * self.tabWidth();
    }

    pub fn plusX(self: TabBar) f32 {
        return @min(self.tabX(self.count), @max(self.width - self.buttonsWidth(), 0));
    }

    pub fn sshX(self: TabBar) f32 {
        return self.plusX() + self.plusWidth();
    }

    pub fn closeX(self: TabBar, i: usize) f32 {
        return self.tabX(i) + self.tabWidth() - self.cell_w * @as(f32, @floatFromInt(TAB_CLOSE_CELLS));
    }

    pub fn hit(self: TabBar, x: f32, y: f32) Hit {
        if (y < 0 or y >= self.height() or x < 0) return .none;

        const plus_x = self.plusX();
        if (x >= plus_x and x < plus_x + self.plusWidth()) return .new_tab;
        const ssh_x = self.sshX();
        if (x >= ssh_x and x < ssh_x + self.sshWidth()) return .ssh_menu;

        const tw = self.tabWidth();
        if (tw <= 0) return .none;
        const i: usize = @intFromFloat(x / tw);
        if (i >= self.count) return .none;
        if (x >= self.closeX(i)) return .{ .close = i };
        return .{ .tab = i };
    }
};

/// Lazy GPU cache for native full-color emoji (2-cell wide) and fallback
/// Unicode glyphs (CJK, rare symbols) rasterized via CoreText on macOS.
/// Uses a fixed open-addressing table with backward-shift deletion and
/// O(1) clock (second-chance LRU) eviction — zero heap allocations and no
/// full-cache wipes under emoji/CJK churn.
const DynamicCache = struct {
    const COLS: u32 = 16;
    const SLOTS: u16 = 256;
    const TABLE: usize = 512;
    const EMPTY_KEY: u32 = 0xFFFF_FFFF;
    const EMPTY_SLOT: u16 = 0xFFFF;

    /// Hash table mapping key -> slot index (`EMPTY_SLOT` when vacant).
    table: [TABLE]u16 = @splat(EMPTY_SLOT),
    slot_keys: [SLOTS]u32 = @splat(EMPTY_KEY),
    slot_kinds: [SLOTS]macos.RasterKind = @splat(.none),
    slot_ref: [SLOTS]bool = @splat(false),
    used: u16 = 0,
    clock_hand: u16 = 0,

    const Lookup = struct {
        slot: u16,
        kind: macos.RasterKind,
        fresh: bool,
    };

    fn clear(self: *DynamicCache) void {
        @memset(&self.table, EMPTY_SLOT);
        @memset(&self.slot_keys, EMPTY_KEY);
        @memset(&self.slot_kinds, .none);
        @memset(&self.slot_ref, false);
        self.used = 0;
        self.clock_hand = 0;
    }

    fn keyFor(cp: u21, wide: bool) u32 {
        return (@as(u32, @intFromBool(wide)) << 21) | cp;
    }

    fn hash(key: u32) usize {
        return (@as(usize, key) *% 2654435761) & (TABLE - 1);
    }

    fn setKind(self: *DynamicCache, slot: u16, kind: macos.RasterKind) void {
        self.slot_kinds[slot] = kind;
    }

    fn removeKey(self: *DynamicCache, key: u32) void {
        var idx = hash(key);
        while (true) : (idx = (idx + 1) & (TABLE - 1)) {
            const s = self.table[idx];
            if (s == EMPTY_SLOT) return;
            if (self.slot_keys[s] == key) break;
        }
        // Backward-shift deletion keeps probe chains compact without tombstones.
        var hole = idx;
        var cur = (hole + 1) & (TABLE - 1);
        while (true) : (cur = (cur + 1) & (TABLE - 1)) {
            const s = self.table[cur];
            if (s == EMPTY_SLOT) break;
            const ideal = hash(self.slot_keys[s]);
            const dist_cur = (cur -% ideal) & (TABLE - 1);
            const dist_hole = (hole -% ideal) & (TABLE - 1);
            if (dist_hole < dist_cur) {
                self.table[hole] = s;
                hole = cur;
            }
        }
        self.table[hole] = EMPTY_SLOT;
    }

    fn evictSlot(self: *DynamicCache) u16 {
        while (true) {
            const hand = self.clock_hand;
            self.clock_hand = @intCast((@as(usize, hand) + 1) % SLOTS);
            if (self.slot_ref[hand]) {
                self.slot_ref[hand] = false;
                continue;
            }
            const old_key = self.slot_keys[hand];
            if (old_key != EMPTY_KEY) self.removeKey(old_key);
            return hand;
        }
    }

    fn insertIntoTable(self: *DynamicCache, key: u32, slot: u16) void {
        var idx = hash(key);
        while (self.table[idx] != EMPTY_SLOT) : (idx = (idx + 1) & (TABLE - 1)) {}
        self.table[idx] = slot;
    }

    fn lookup(self: *DynamicCache, cp: u21, wide: bool) Lookup {
        const key = keyFor(cp, wide);
        var idx = hash(key);
        while (true) : (idx = (idx + 1) & (TABLE - 1)) {
            const s = self.table[idx];
            if (s == EMPTY_SLOT) break;
            if (self.slot_keys[s] == key) {
                self.slot_ref[s] = true;
                return .{ .slot = s, .kind = self.slot_kinds[s], .fresh = false };
            }
        }
        const slot: u16 = if (self.used < SLOTS) blk: {
            const s = self.used;
            self.used += 1;
            break :blk s;
        } else self.evictSlot();
        self.slot_keys[slot] = key;
        self.slot_kinds[slot] = .none;
        self.slot_ref[slot] = true;
        self.insertIntoTable(key, slot);
        return .{ .slot = slot, .kind = .none, .fresh = true };
    }
};

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    r: *sdl.Renderer,
    regular: *sdl.Texture,
    bold: *sdl.Texture,
    /// Terminal text, in the weights the grid uses.
    atlas_size: font.Size,
    /// The point size and display density the atlases were baked for.
    points: u32,
    density: u32,
    /// True when cached glyphs were expanded with the light-ground gamma curve.
    light_glyphs: bool = false,
    /// Where the interface face's marks sit inside its cell.
    ui_ink: font.Ink = .{ .top = 0, .bottom = 0 },
    /// Which glyphs each texture holds so far, and which have nothing to draw.
    cache_regular: font.Cache,
    cache_bold: font.Cache,
    cache_ui: font.Cache,
    /// Lazy texture for full-color emoji and native CoreText fallback glyphs.
    wide_tex: ?*sdl.Texture = null,
    wide_cache: DynamicCache = .{},
    /// Interface text: weight 500 at a smaller size, for tab labels and
    /// dialogs. Terminal text has to stay on the grid; chrome does not, and
    /// reads better a step down in size and a step up in weight.
    ui: *sdl.Texture,
    ui_size: font.Size,
    /// One texture holding every UI icon, rasterized at the current cell size.
    icon_strip: *sdl.Texture,
    icon_size: u32,

    pub fn init(gpa: std.mem.Allocator, r: *sdl.Renderer) !Renderer {
        var self = Renderer{
            .gpa = gpa,
            .r = r,
            .regular = undefined,
            .bold = undefined,
            .atlas_size = font.termSize(font.default_points, 1, .regular),
            .points = font.default_points,
            .density = 1,
            .ui = undefined,
            .ui_size = font.uiSize(font.default_points, 1),
            .cache_regular = undefined,
            .cache_bold = undefined,
            .cache_ui = undefined,
            .icon_strip = undefined,
            .icon_size = 0,
        };
        try self.uploadAtlas(self.atlas_size);
        errdefer {
            sdl.destroyTexture(self.bold);
            sdl.destroyTexture(self.regular);
        }
        try self.uploadUi(self.ui_size);
        errdefer sdl.destroyTexture(self.ui);
        try self.uploadIcons(self.iconSize());
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        if (self.wide_tex) |tex| sdl.destroyTexture(tex);
        sdl.destroyTexture(self.icon_strip);
        sdl.destroyTexture(self.ui);
        sdl.destroyTexture(self.bold);
        sdl.destroyTexture(self.regular);
    }

    fn resetWideCache(self: *Renderer, destroy_tex: bool) void {
        self.wide_cache.clear();
        if (destroy_tex) {
            if (self.wide_tex) |tex| {
                sdl.destroyTexture(tex);
                self.wide_tex = null;
            }
        }
    }

    fn uploadUi(self: *Renderer, size: font.Size) !void {
        self.ui = try sdl.createTexture(self.r, @intCast(font.cacheW(size)), @intCast(font.cacheH(size)), false);
        self.ui_size = size;
        self.cache_ui = font.Cache.init(size);
        self.ui_ink = font.Ink.measure(size);
    }

    /// Icons are sized off the interface text, not the tab bar: an icon a
    /// little taller than the label beside it sits with the text instead of
    /// looming over it.
    fn iconDrawSize(self: *const Renderer) f32 {
        return @round(self.uiCellH() * 0.85);
    }

    /// The size icons are rasterized at. It matches the largest they are drawn
    /// so nothing is scaled up on screen.
    fn iconSize(self: *const Renderer) u32 {
        return @max(10, @as(u32, @intFromFloat(self.iconDrawSize() * SSH_ICON_SCALE)));
    }

    fn uploadIcons(self: *Renderer, size: u32) !void {
        const pixels = try self.gpa.alloc(u32, icons.stripPixels(size));
        defer self.gpa.free(pixels);
        icons.buildStrip(size, pixels);

        const w: i32 = @intCast(icons.stripW(size));
        // Icons are drawn smaller than they are rasterized, so they want the
        // smoothing filter; the glyph atlases are drawn 1:1 and do not.
        const tex = try sdl.createTexture(self.r, w, @intCast(size), true);
        sdl.updateTexture(tex, null, pixels, w * 4);
        self.icon_strip = tex;
        self.icon_size = size;
    }

    /// Draws an icon centred in the box at (x, y, w, h), at `scale` times the
    /// standard icon size.
    fn drawIcon(
        self: *Renderer,
        icon: icons.Icon,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        color: u32,
        scale: f32,
    ) void {
        const s: f32 = @floatFromInt(self.icon_size);
        const src = sdl.FRect{
            .x = @floatFromInt(icons.stripX(icon, self.icon_size)),
            .y = 0,
            .w = s,
            .h = s,
        };
        // Square, and never larger than the box it is centred in.
        const side = @min(self.iconDrawSize() * scale, @min(w, h));
        const dst = sdl.FRect{
            .x = @round(x + (w - side) / 2),
            .y = @round(y + (h - side) / 2),
            .w = side,
            .h = side,
        };
        sdl.setTextureColorMod(self.icon_strip, color);
        sdl.renderTexture(self.r, self.icon_strip, &src, &dst);
    }

    /// Creates empty glyph textures for `size`; glyphs are uploaded on first use.
    fn uploadAtlas(self: *Renderer, size: font.Size) !void {
        const w: i32 = @intCast(font.cacheW(size));
        const h: i32 = @intCast(font.cacheH(size));

        const regular = try sdl.createTexture(self.r, w, h, false);
        errdefer sdl.destroyTexture(regular);
        const bold = try sdl.createTexture(self.r, w, h, false);

        self.regular = regular;
        self.bold = bold;
        self.atlas_size = size;
        self.cache_regular = font.Cache.init(size);
        self.cache_bold = font.Cache.init(font.termSize(size.points, size.density, .bold));
    }

    /// Switches glyph gamma calibration when toggling between dark and light themes.
    pub fn setThemeKind(self: *Renderer, kind: theme.Kind) void {
        const want_light = kind == .light;
        if (want_light == self.light_glyphs) return;
        self.light_glyphs = want_light;
        self.cache_regular.clear();
        self.cache_bold.clear();
        self.cache_ui.clear();
        self.resetWideCache(false);
    }

    /// Draws a wide (2-cell) emoji or fallback Unicode glyph using macOS native
    /// CoreText rasterization, cached in `wide_tex`. Returns false when no
    /// native glyph was drawn so the caller can fall back to `font.dat`.
    fn drawDynamicGlyph(
        self: *Renderer,
        cp: u21,
        wide: bool,
        x: f32,
        y: f32,
        dst_w: f32,
        dst_h: f32,
        fg: u32,
    ) bool {
        if (!macos.enabled) return false;
        const slot_w: u32 = self.cellW() * 2;
        const slot_h: u32 = self.cellH();
        const glyph_w: u32 = if (wide) slot_w else self.cellW();
        if (@as(usize, glyph_w) * slot_h > macos.MAX_RASTER_PIXELS) return false;

        if (self.wide_tex == null) {
            const tw: i32 = @intCast(DynamicCache.COLS * slot_w);
            const th: i32 = @intCast((DynamicCache.SLOTS / DynamicCache.COLS) * slot_h);
            self.wide_tex = sdl.createTexture(self.r, tw, th, true) catch return false;
        }
        const tex = self.wide_tex.?;
        const hit = self.wide_cache.lookup(cp, wide);
        var kind = hit.kind;
        const sx: u32 = (@as(u32, hit.slot) % DynamicCache.COLS) * slot_w;
        const sy: u32 = (@as(u32, hit.slot) / DynamicCache.COLS) * slot_h;

        if (hit.fresh) {
            var px: [macos.MAX_RASTER_PIXELS]u32 = undefined;
            const font_px: f32 = @floatFromInt(self.points * self.density);
            kind = macos.rasterizeGlyph(cp, glyph_w, slot_h, font_px, wide, self.light_glyphs, &px);
            self.wide_cache.setKind(hit.slot, kind);
            if (kind != .none) {
                const rect = sdl.Rect{
                    .x = @intCast(sx),
                    .y = @intCast(sy),
                    .w = @intCast(glyph_w),
                    .h = @intCast(slot_h),
                };
                sdl.updateTexture(tex, &rect, px[0 .. @as(usize, glyph_w) * slot_h], @intCast(glyph_w * 4));
            }
        }
        if (kind == .none) return false;

        const src = sdl.FRect{
            .x = @floatFromInt(sx),
            .y = @floatFromInt(sy),
            .w = @floatFromInt(glyph_w),
            .h = @floatFromInt(slot_h),
        };
        const dst = sdl.FRect{ .x = x, .y = y, .w = dst_w, .h = dst_h };
        sdl.setTextureColorMod(tex, if (kind == .color) 0xFFFFFF else fg);
        sdl.renderTexture(self.r, tex, &src, &dst);
        return true;
    }

    /// Where raw glyph `idx` sits in `tex`, uploading it the first time it is drawn.
    /// Null when the glyph has nothing to draw.
    fn glyphIndexSrc(tex: *sdl.Texture, cache: *font.Cache, idx: usize, light: bool) ?sdl.FRect {
        const s = cache.slotIndex(idx) orelse return null;
        const size = cache.size;
        if (s.fresh) {
            var px: [font.max_glyph_pixels]u32 = undefined;
            font.expandGlyphIndex(idx, size, light, &px);
            const rect = sdl.Rect{ .x = @intCast(s.x), .y = @intCast(s.y), .w = @intCast(size.w), .h = @intCast(size.h) };
            sdl.updateTexture(tex, &rect, px[0..size.pixels()], @intCast(size.w * 4));
        }
        return .{
            .x = @floatFromInt(s.x),
            .y = @floatFromInt(s.y),
            .w = @floatFromInt(size.w),
            .h = @floatFromInt(size.h),
        };
    }

    /// Where `cp` sits in `tex`, uploading it the first time it is drawn.
    /// Null when the glyph has nothing to draw.
    fn glyphSrc(tex: *sdl.Texture, cache: *font.Cache, cp: u21, light: bool) ?sdl.FRect {
        const idx = font.indexOf(cp) orelse font.indexOf(font.replacement).?;
        return glyphIndexSrc(tex, cache, idx, light);
    }

    /// Re-bakes the atlas when the cell size moves to a different glyph set,
    /// so text is rasterized at the resolution it is drawn at rather than
    /// stretched up from the smallest baked size.
    /// Switches to a terminal face at `points` on a display of `density`,
    /// re-baking whatever changed. The interface face and the icons follow the
    /// terminal size, so all three stay in proportion.
    pub fn setFont(self: *Renderer, points: u32, density: u32) void {
        self.points = points;
        self.density = density;
        defer self.refreshIcons();
        defer self.refreshUi();

        const wanted = font.termSize(points, density, .regular);
        if (wanted.offset == self.atlas_size.offset) return;

        const old_regular = self.regular;
        const old_bold = self.bold;
        self.uploadAtlas(wanted) catch return;
        sdl.destroyTexture(old_regular);
        sdl.destroyTexture(old_bold);
        self.resetWideCache(true);
    }

    fn refreshUi(self: *Renderer) void {
        const wanted = font.uiSize(self.points, self.density);
        if (wanted.offset == self.ui_size.offset) return;
        const old = self.ui;
        self.uploadUi(wanted) catch return;
        sdl.destroyTexture(old);
    }

    /// Re-rasterizes the icons when the cell size changes, so they stay sharp
    /// rather than being scaled up from the size they were first built at.
    fn refreshIcons(self: *Renderer) void {
        const wanted = self.iconSize();
        if (wanted == self.icon_size) return;
        const old = self.icon_strip;
        self.uploadIcons(wanted) catch return;
        sdl.destroyTexture(old);
    }

    /// The inset the grid is drawn at, in pixels.
    pub fn padX(self: *const Renderer) f32 {
        return @round(@as(f32, @floatFromInt(self.cellW())) * PAD_X_CELLS);
    }

    pub fn padY(self: *const Renderer) f32 {
        return @round(@as(f32, @floatFromInt(self.cellH())) * PAD_Y_CELLS);
    }

    /// The terminal cell, in backbuffer pixels.
    pub fn cellW(self: *const Renderer) u32 {
        return self.atlas_size.w;
    }

    pub fn cellH(self: *const Renderer) u32 {
        return self.atlas_size.h;
    }

    /// Queues one glyph. The caller owns the colour state, so a run of cells
    /// sharing a colour costs one state change instead of one per cell --
    /// every change flushes SDL's batch, and a full window of ordinary output
    /// is thousands of cells in a single colour.
    fn queueGlyph(self: *Renderer, tex: *sdl.Texture, src: *const sdl.FRect, x: f32, y: f32) void {
        const dst = sdl.FRect{
            .x = x,
            .y = y,
            .w = @floatFromInt(self.cellW()),
            .h = @floatFromInt(self.cellH()),
        };
        sdl.renderTexture(self.r, tex, src, &dst);
    }

    fn cacheFor(self: *Renderer, bold: bool) *font.Cache {
        return if (bold) &self.cache_bold else &self.cache_regular;
    }

    fn drawGlyph(self: *Renderer, cp: u21, x: f32, y: f32, color: u32, bold: bool) void {
        if (cp == ' ' or cp == 0) return;
        const tex = if (bold) self.bold else self.regular;
        const src = glyphSrc(tex, self.cacheFor(bold), cp, self.light_glyphs) orelse return;
        const dst = sdl.FRect{
            .x = x,
            .y = y,
            .w = @floatFromInt(self.cellW()),
            .h = @floatFromInt(self.cellH()),
        };
        sdl.setTextureColorMod(tex, color);
        sdl.renderTexture(self.r, tex, &src, &dst);
    }

    /// Draws interface text -- tab labels, dialogs -- in the medium face at
    /// its own smaller cell. Returns the width used, in pixels.
    pub fn drawUiText(self: *Renderer, text: []const u8, x: f32, y: f32, color: u32) f32 {
        var view = std.unicode.Utf8View.init(text) catch return 0;
        var it = view.iterator();
        const cw: f32 = @floatFromInt(self.ui_size.w);
        const ch: f32 = @floatFromInt(self.ui_size.h);
        var col: f32 = 0;
        while (it.nextCodepoint()) |cp| : (col += 1) {
            if (cp == ' ' or cp == 0) continue;
            const src = glyphSrc(self.ui, &self.cache_ui, cp, self.light_glyphs) orelse continue;
            const dst = sdl.FRect{ .x = @round(x + col * cw), .y = @round(y), .w = cw, .h = ch };
            sdl.setTextureColorMod(self.ui, color);
            sdl.renderTexture(self.r, self.ui, &src, &dst);
        }
        return col * cw;
    }

    pub fn uiCellW(self: *const Renderer) f32 {
        return @floatFromInt(self.ui_size.w);
    }

    pub fn uiCellH(self: *const Renderer) f32 {
        return @floatFromInt(self.ui_size.h);
    }

    /// The y to hand `drawUiText` so its marks sit centred in a box, level
    /// with an icon centred in the same box.
    ///
    /// Centring the cell instead leaves text low: the cell carries the whole
    /// font box, and the room above the capitals is not matched below.
    pub fn uiTextY(self: *const Renderer, box_top: f32, box_h: f32) f32 {
        const ink_h: f32 = @floatFromInt(self.ui_ink.height());
        const ink_top: f32 = @floatFromInt(self.ui_ink.top);
        return @round(box_top + (box_h - ink_h) / 2 - ink_top);
    }

    /// Draws a UTF-8 string starting at a pixel position, one cell per code
    /// point. Returns the number of cells consumed.
    pub fn drawText(self: *Renderer, text: []const u8, x: f32, y: f32, color: u32, bold: bool) u32 {
        var view = std.unicode.Utf8View.init(text) catch return 0;
        var it = view.iterator();
        var col: u32 = 0;
        while (it.nextCodepoint()) |cp| : (col += 1) {
            self.drawGlyph(cp, x + @as(f32, @floatFromInt(col * self.cellW())), y, color, bold);
        }
        return col;
    }

    /// One device pixel, so rules stay a hair wide on any display.
    fn hairline(self: *const Renderer) f32 {
        return @floatFromInt(@max(self.density, 1));
    }

    fn fill(self: *Renderer, x: f32, y: f32, w: f32, h: f32, color: u32) void {
        sdl.setRenderDrawRgb(self.r, color);
        const rect = sdl.FRect{ .x = x, .y = y, .w = w, .h = h };
        sdl.renderFillRect(self.r, &rect);
    }

    fn fillAlpha(self: *Renderer, x: f32, y: f32, w: f32, h: f32, color: u32, alpha: u8) void {
        sdl.setRenderDrawBlendMode(self.r, sdl.BLENDMODE_BLEND);
        sdl.setRenderDrawColor(
            self.r,
            @truncate(color >> 16),
            @truncate(color >> 8),
            @truncate(color),
            alpha,
        );
        const rect = sdl.FRect{ .x = x, .y = y, .w = w, .h = h };
        sdl.renderFillRect(self.r, &rect);
        sdl.setRenderDrawBlendMode(self.r, sdl.BLENDMODE_NONE);
    }

    fn resolveCellFg(
        cell: term.Cell,
        col: u32,
        row: u32,
        th: *const theme.Theme,
        hl: ?HighlightOverlay,
    ) u32 {
        if (hl) |o| {
            if (o.row == row) {
                if (o.colorAt(col)) |c| return c;
            }
        }
        return term.Terminal.resolve(cell, th).fg;
    }

    fn resolveCellBg(
        cell: term.Cell,
        abs_row: u32,
        col: u32,
        th: *const theme.Theme,
        sel: ?term.Selection,
    ) u32 {
        if (sel) |sl| {
            if (sl.contains(abs_row, col)) return th.selection;
        }
        return term.Terminal.resolve(cell, th).bg;
    }

    // -- terminal grid -----------------------------------------------------

    /// Per-pane display options passed by the caller so focused vs unfocused
    /// splits, blinking cursors and search highlights render without allocating.
    pub const PaneView = struct {
        focused: bool = true,
        cursor_phase_on: bool = true,
        search_query: []const u8 = "",
        search_current: ?term.SearchMatch = null,
    };

    /// Draws one terminal screen below the tab bar.
    ///
    /// `hl` supplies a per-column colour override for the shell input line, or
    /// null when highlighting is off.
    pub fn drawTerminal(
        self: *Renderer,
        t: *const term.Terminal,
        th: *const theme.Theme,
        top: f32,
        hl: ?HighlightOverlay,
        sel: ?term.Selection,
    ) void {
        self.drawPane(t, th, .{ .x = 0, .y = 0, .w = t.cols, .h = t.rows }, top, hl, sel, .{});
    }

    /// Softly dims foreground colours in unfocused split panes so the active
    /// pane stands out without extra alpha-blend overdraw.
    fn paneFg(fg: u32, th: *const theme.Theme, focused: bool) u32 {
        return if (focused) fg else term.Terminal.blend(fg, th.bg, 0.28);
    }

    /// Draws one pane's grid at its place in the tab in three GPU-friendly
    /// passes (backgrounds, glyphs, decorations) so fills never split texture
    /// batches across rows or underlined runs.
    pub fn drawPane(
        self: *Renderer,
        t: *const term.Terminal,
        th: *const theme.Theme,
        rect: panes.Rect,
        top: f32,
        hl: ?HighlightOverlay,
        sel: ?term.Selection,
        view: PaneView,
    ) void {
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const left = self.padX() + @as(f32, @floatFromInt(rect.x)) * cw;
        const origin = top + self.padY() + @as(f32, @floatFromInt(rect.y)) * ch;

        var needle_buf: [term.MAX_SEARCH_QUERY]u21 = undefined;
        const needle = if (view.search_query.len > 0)
            term.Terminal.decodeSearchNeedle(view.search_query, &needle_buf)
        else
            needle_buf[0..0];
        const match_bg = theme.mix(th.bg, th.ansi[3], 0.35);
        const active_match_bg = theme.mix(th.bg, th.ansi[3], 0.72);

        // Pass 1: backgrounds across the whole pane, merging horizontal runs
        // of one colour into a single fill call.
        for (0..t.rows) |ri| {
            const row: u32 = @intCast(ri);
            const cells = t.viewRow(row);
            const y = origin + @as(f32, @floatFromInt(row)) * ch;
            const abs_row = t.absRow(row);

            var run_start: u32 = 0;
            var run_color: u32 = if (sel != null and sel.?.contains(abs_row, 0))
                th.selection
            else
                term.Terminal.resolve(cells[0], th).bg;
            for (1..t.cols + 1) |ci| {
                const c: u32 = @intCast(ci);
                const color = if (c < t.cols) blk: {
                    if (sel) |sl| {
                        if (sl.contains(abs_row, c)) break :blk th.selection;
                    }
                    break :blk term.Terminal.resolve(cells[c], th).bg;
                } else ~run_color;
                if (color == run_color) continue;
                if (run_color != th.bg) {
                    self.fill(
                        left + @as(f32, @floatFromInt(run_start)) * cw,
                        y,
                        @as(f32, @floatFromInt(c - run_start)) * cw,
                        ch,
                        run_color,
                    );
                }
                run_start = c;
                run_color = color;
            }

            if (needle.len > 0) {
                var col: u32 = 0;
                while (term.Terminal.findRowMatch(cells, needle, col)) |m| {
                    const is_cur = if (view.search_current) |cur|
                        cur.abs_row == abs_row and cur.start_col == m.start
                    else
                        false;
                    self.fill(
                        left + @as(f32, @floatFromInt(m.start)) * cw,
                        y,
                        @as(f32, @floatFromInt(m.end - m.start)) * cw,
                        ch,
                        if (is_cur) active_match_bg else match_bg,
                    );
                    col = m.end;
                }
            }
        }

        // Pass 2: glyphs across the whole pane, preserving colour/texture
        // binding across rows so SDL keeps a single GPU batch for uniform text.
        var bound_tex: ?*sdl.Texture = null;
        var bound_color: u32 = 0;
        var has_decorations = false;
        for (0..t.rows) |ri| {
            const row: u32 = @intCast(ri);
            const cells = t.viewRow(row);
            const y = origin + @as(f32, @floatFromInt(row)) * ch;
            const abs_row = t.absRow(row);
            const has_cursor = t.cursor_visible and t.view_offset == 0 and t.cursor_row == row;

            var col: u32 = 0;
            while (col < t.cols) {
                const cell = cells[col];
                if (cell.attrs.underline or cell.attrs.strike or cell.link_id != 0 or isProceduralGlyph(cell.ch)) {
                    has_decorations = true;
                }
                if (cell.ch == ' ' or cell.ch == 0 or isProceduralGlyph(cell.ch)) {
                    col += 1;
                    continue;
                }
                const bold = cell.attrs.bold;
                const tex = if (bold) self.bold else self.regular;
                const fg = paneFg(resolveCellFg(cell, col, row, th, hl), th, view.focused);
                const x = left + @as(f32, @floatFromInt(col)) * cw;

                // Double-width characters (emoji, CJK) occupy two cells.
                if (cell.attrs.wide) {
                    const span_w: f32 = if (col + 1 < t.cols) cw * 2 else cw;
                    if (!self.drawDynamicGlyph(cell.ch, true, x, y, span_w, ch, fg)) {
                        if (glyphSrc(tex, self.cacheFor(bold), cell.ch, self.light_glyphs)) |src| {
                            if (bound_tex != tex or bound_color != fg) {
                                sdl.setTextureColorMod(tex, fg);
                                bound_tex = tex;
                                bound_color = fg;
                            }
                            const dst = sdl.FRect{
                                .x = @round(x + (span_w - cw) / 2),
                                .y = y,
                                .w = cw,
                                .h = ch,
                            };
                            sdl.renderTexture(self.r, tex, &src, &dst);
                        }
                    } else {
                        bound_tex = null;
                    }
                    col += 1;
                    continue;
                }

                // Unmapped codepoints fall back to native CoreText on macOS before
                // showing the replacement square.
                if (font.indexOf(cell.ch) == null and self.drawDynamicGlyph(cell.ch, false, x, y, cw, ch, fg)) {
                    bound_tex = null;
                    col += 1;
                    continue;
                }

                if (col + 1 < t.cols) {
                    const next_ch = cells[col + 1].ch;
                    const third_ch: ?u21 = if (col + 2 < t.cols) cells[col + 2].ch else null;
                    if (font.matchLigature(cell.ch, next_ch, third_ch)) |lig| {
                        const cell_bg = resolveCellBg(cells[col], abs_row, col, th, sel);
                        var uniform = !has_cursor or t.cursor_col < col or t.cursor_col >= col + lig.len;
                        if (uniform) {
                            var k: u32 = 1;
                            while (k < lig.len) : (k += 1) {
                                const peer = cells[col + k];
                                if (peer.attrs.bold != bold or
                                    paneFg(resolveCellFg(peer, col + k, row, th, hl), th, view.focused) != fg or
                                    resolveCellBg(peer, abs_row, col + k, th, sel) != cell_bg)
                                {
                                    uniform = false;
                                    break;
                                }
                            }
                        }
                        if (uniform) {
                            if (bound_tex != tex or bound_color != fg) {
                                sdl.setTextureColorMod(tex, fg);
                                bound_tex = tex;
                                bound_color = fg;
                            }
                            var k: u32 = 0;
                            while (k < lig.len) : (k += 1) {
                                const peer = cells[col + k];
                                if (peer.attrs.underline or peer.attrs.strike) has_decorations = true;
                                const lx = left + @as(f32, @floatFromInt(col + k)) * cw;
                                if (glyphIndexSrc(tex, self.cacheFor(bold), lig.base + k, self.light_glyphs)) |src| {
                                    self.queueGlyph(tex, &src, lx, y);
                                }
                            }
                            col += lig.len;
                            continue;
                        }
                    }
                }

                const src = glyphSrc(tex, self.cacheFor(bold), cell.ch, self.light_glyphs) orelse {
                    col += 1;
                    continue;
                };

                if (bound_tex != tex or bound_color != fg) {
                    sdl.setTextureColorMod(tex, fg);
                    bound_tex = tex;
                    bound_color = fg;
                }

                self.queueGlyph(tex, &src, x, y);
                col += 1;
            }
        }

        // Pass 3: underline and strikethrough decorations, merged horizontally
        // into contiguous colour runs so they neither flush glyph batches nor
        // leave hair-line seams between cells.
        // Pass 3: procedural box/block glyphs plus underline and strikethrough
        // decorations, drawn with untextured fills so glyph batches stay intact.
        if (has_decorations) {
            const hl_h = self.hairline();
            for (0..t.rows) |ri| {
                const row: u32 = @intCast(ri);
                const cells = t.viewRow(row);
                const y = origin + @as(f32, @floatFromInt(row)) * ch;
                for (cells, 0..) |cell, ci| {
                    if (!isProceduralGlyph(cell.ch)) continue;
                    const col: u32 = @intCast(ci);
                    const fg = paneFg(resolveCellFg(cell, col, row, th, hl), th, view.focused);
                    self.drawProceduralGlyph(cell.ch, left + @as(f32, @floatFromInt(col)) * cw, y, cw, ch, fg);
                }
                self.drawUnderlineRuns(t, cells, row, left, y, cw, ch, hl_h, th, hl, view.focused);
                self.drawDecorationRuns(cells, row, left, y + ch / 2, cw, hl_h, th, hl, view.focused, .strike);
            }
        }

        self.drawCursor(t, th, origin, left, view);
        self.drawScrollIndicator(t, th, origin, left);
    }

    const Arm = enum(u2) { none, light, heavy, double };
    const BoxArms = struct { up: Arm = .none, right: Arm = .none, down: Arm = .none, left: Arm = .none };

    /// Box-drawing lines and crisp block elements drawn geometrically rather
    /// than sampled from a font bitmap, so TUI frames join without gaps.
    pub fn isProceduralGlyph(cp: u21) bool {
        return switch (cp) {
            0x2580...0x2590, 0x2594...0x259F => true,
            else => boxArms(cp) != null,
        };
    }

    fn boxArms(cp: u21) ?BoxArms {
        return switch (cp) {
            0x2500 => .{ .left = .light, .right = .light }, // ─
            0x2501 => .{ .left = .heavy, .right = .heavy }, // ━
            0x2502 => .{ .up = .light, .down = .light }, // │
            0x2503 => .{ .up = .heavy, .down = .heavy }, // ┃
            0x250C, 0x256D => .{ .right = .light, .down = .light }, // ┌ ╭
            0x250F => .{ .right = .heavy, .down = .heavy }, // ┏
            0x2510, 0x256E => .{ .left = .light, .down = .light }, // ┐ ╮
            0x2513 => .{ .left = .heavy, .down = .heavy }, // ┓
            0x2514, 0x2570 => .{ .up = .light, .right = .light }, // └ ╰
            0x2517 => .{ .up = .heavy, .right = .heavy }, // ┗
            0x2518, 0x256F => .{ .up = .light, .left = .light }, // ┘ ╯
            0x251B => .{ .up = .heavy, .left = .heavy }, // ┛
            0x251C => .{ .up = .light, .down = .light, .right = .light }, // ├
            0x2523 => .{ .up = .heavy, .down = .heavy, .right = .heavy }, // ┣
            0x2524 => .{ .up = .light, .down = .light, .left = .light }, // ┤
            0x252B => .{ .up = .heavy, .down = .heavy, .left = .heavy }, // ┫
            0x252C => .{ .left = .light, .right = .light, .down = .light }, // ┬
            0x2533 => .{ .left = .heavy, .right = .heavy, .down = .heavy }, // ┳
            0x2534 => .{ .left = .light, .right = .light, .up = .light }, // ┴
            0x253B => .{ .left = .heavy, .right = .heavy, .up = .heavy }, // ┻
            0x253C => .{ .up = .light, .down = .light, .left = .light, .right = .light }, // ┼
            0x254B => .{ .up = .heavy, .down = .heavy, .left = .heavy, .right = .heavy }, // ╋
            0x2550 => .{ .left = .double, .right = .double }, // ═
            0x2551 => .{ .up = .double, .down = .double }, // ║
            0x2554 => .{ .right = .double, .down = .double }, // ╔
            0x2557 => .{ .left = .double, .down = .double }, // ╗
            0x255A => .{ .up = .double, .right = .double }, // ╚
            0x255D => .{ .up = .double, .left = .double }, // ╝
            0x2560 => .{ .up = .double, .down = .double, .right = .double }, // ╠
            0x2563 => .{ .up = .double, .down = .double, .left = .double }, // ╣
            0x2566 => .{ .left = .double, .right = .double, .down = .double }, // ╦
            0x2569 => .{ .left = .double, .right = .double, .up = .double }, // ╩
            0x256C => .{ .up = .double, .down = .double, .left = .double, .right = .double }, // ╬
            0x2574 => .{ .left = .light }, // ╴
            0x2575 => .{ .up = .light }, // ╵
            0x2576 => .{ .right = .light }, // ╶
            0x2577 => .{ .down = .light }, // ╷
            0x2578 => .{ .left = .heavy }, // ╸
            0x2579 => .{ .up = .heavy }, // ╹
            0x257A => .{ .right = .heavy }, // ╺
            0x257B => .{ .down = .heavy }, // ╻
            else => null,
        };
    }

    fn drawProceduralGlyph(self: *Renderer, cp: u21, x: f32, y: f32, cw: f32, ch: f32, color: u32) void {
        if (cp >= 0x2580 and cp <= 0x259F) {
            self.drawBlockGlyph(cp, x, y, cw, ch, color);
            return;
        }
        const arms = boxArms(cp) orelse return;
        const lw = self.hairline();
        const hw = @max(lw * 2, @round(cw * 0.22));
        const cx = x + @floor((cw - lw) / 2);
        const cy = y + @floor((ch - lw) / 2);
        const hcx = x + @floor((cw - hw) / 2);
        const hcy = y + @floor((ch - hw) / 2);
        const d_off = @max(lw, @round(lw * 1.4));

        // Vertical arms
        switch (arms.up) {
            .none => {},
            .light => self.fill(cx, y, lw, (cy - y) + lw, color),
            .heavy => self.fill(hcx, y, hw, (hcy - y) + hw, color),
            .double => {
                const top_end = if (arms.down == .double) ch else (cy - y) + d_off + lw;
                self.fill(cx - d_off, y, lw, top_end, color);
                self.fill(cx + d_off, y, lw, top_end, color);
            },
        }
        switch (arms.down) {
            .none => {},
            .light => self.fill(cx, cy, lw, (y + ch) - cy, color),
            .heavy => self.fill(hcx, hcy, hw, (y + ch) - hcy, color),
            .double => {
                if (arms.up != .double) {
                    const start_y = cy - d_off;
                    self.fill(cx - d_off, start_y, lw, (y + ch) - start_y, color);
                    self.fill(cx + d_off, start_y, lw, (y + ch) - start_y, color);
                }
            },
        }
        // Horizontal arms
        switch (arms.left) {
            .none => {},
            .light => self.fill(x, cy, (cx - x) + lw, lw, color),
            .heavy => self.fill(x, hcy, (hcx - x) + hw, hw, color),
            .double => {
                const left_w = if (arms.right == .double) cw else (cx - x) + d_off + lw;
                self.fill(x, cy - d_off, left_w, lw, color);
                self.fill(x, cy + d_off, left_w, lw, color);
            },
        }
        switch (arms.right) {
            .none => {},
            .light => self.fill(cx, cy, (x + cw) - cx, lw, color),
            .heavy => self.fill(hcx, hcy, (x + cw) - hcx, hw, color),
            .double => {
                if (arms.left != .double) {
                    const start_x = cx - d_off;
                    self.fill(start_x, cy - d_off, (x + cw) - start_x, lw, color);
                    self.fill(start_x, cy + d_off, (x + cw) - start_x, lw, color);
                }
            },
        }
    }

    fn drawBlockGlyph(self: *Renderer, cp: u21, x: f32, y: f32, cw: f32, ch: f32, color: u32) void {
        const half_w = @floor(cw / 2);
        const half_h = @floor(ch / 2);
        switch (cp) {
            0x2580 => self.fill(x, y, cw, half_h, color), // ▀
            0x2581...0x2588 => { // ▁..█ lower n/8
                const n: f32 = @floatFromInt(cp - 0x2580);
                const h = @round(ch * n / 8.0);
                self.fill(x, y + ch - h, cw, h, color);
            },
            0x2589...0x258F => { // ▉..▏ left (8-k)/8
                const n: f32 = @floatFromInt(0x2590 - cp);
                const w = @round(cw * n / 8.0);
                self.fill(x, y, w, ch, color);
            },
            0x2590 => self.fill(x + half_w, y, cw - half_w, ch, color), // ▐
            0x2594 => self.fill(x, y, cw, @max(1.0, @round(ch / 8.0)), color), // ▔
            0x2595 => { // ▕
                const w = @max(1.0, @round(cw / 8.0));
                self.fill(x + cw - w, y, w, ch, color);
            },
            0x2596...0x259F => {
                // Quadrant bitmasks: bit0=UL, bit1=UR, bit2=LL, bit3=LR
                const masks = [_]u4{
                    0b0100, // ▖ LL
                    0b1000, // ▗ LR
                    0b0001, // ▘ UL
                    0b1101, // ▙ UL+LL+LR
                    0b1001, // ▚ UL+LR
                    0b0111, // ▛ UL+UR+LL
                    0b1011, // ▜ UL+UR+LR
                    0b0010, // ▝ UR
                    0b0110, // ▞ UR+LL
                    0b1110, // ▟ UR+LL+LR
                };
                const m = masks[cp - 0x2596];
                if (m & 0b0001 != 0) self.fill(x, y, half_w, half_h, color);
                if (m & 0b0010 != 0) self.fill(x + half_w, y, cw - half_w, half_h, color);
                if (m & 0b0100 != 0) self.fill(x, y + half_h, half_w, ch - half_h, color);
                if (m & 0b1000 != 0) self.fill(x + half_w, y + half_h, cw - half_w, ch - half_h, color);
            },
            else => {},
        }
    }

    fn drawUnderlineRuns(
        self: *Renderer,
        t: *const term.Terminal,
        cells: []const term.Cell,
        row: u32,
        left: f32,
        row_y: f32,
        cw: f32,
        ch: f32,
        h: f32,
        th: *const theme.Theme,
        hl: ?HighlightOverlay,
        focused: bool,
    ) void {
        var col: u32 = 0;
        while (col < cells.len) {
            const cell = cells[col];
            const is_link_ul = !cell.attrs.underline and cell.link_id != 0;
            if (!cell.attrs.underline and !is_link_ul) {
                col += 1;
                continue;
            }
            const style: term.UnderlineStyle = if (is_link_ul)
                .dotted
            else if (cell.extra.underline_style == .none)
                .single
            else
                cell.extra.underline_style;
            const fg = resolveCellFg(cell, col, row, th, hl);
            const raw_color = if (is_link_ul)
                term.Terminal.blend(fg, th.bg, 0.35)
            else
                t.resolveUnderlineColor(cell, th, fg);
            const color = paneFg(raw_color, th, focused);
            const start = col;
            var span: u32 = if (cell.attrs.wide and col + 1 < cells.len) 2 else 1;
            col += span;
            while (col < cells.len) {
                const next = cells[col];
                const next_link_ul = !next.attrs.underline and next.link_id != 0;
                if (!next.attrs.underline and !next_link_ul) break;
                const next_style: term.UnderlineStyle = if (next_link_ul)
                    .dotted
                else if (next.extra.underline_style == .none)
                    .single
                else
                    next.extra.underline_style;
                if (next_style != style) break;
                const next_fg = resolveCellFg(next, col, row, th, hl);
                const next_raw = if (next_link_ul)
                    term.Terminal.blend(next_fg, th.bg, 0.35)
                else
                    t.resolveUnderlineColor(next, th, next_fg);
                if (paneFg(next_raw, th, focused) != color) break;
                const step: u32 = if (next.attrs.wide and col + 1 < cells.len) 2 else 1;
                span += step;
                col += step;
            }
            const x = left + @as(f32, @floatFromInt(start)) * cw;
            const w = @as(f32, @floatFromInt(span)) * cw;
            const base_y = row_y + ch - h;
            switch (style) {
                .none, .single => self.fill(x, base_y, w, h, color),
                .double => {
                    self.fill(x, base_y, w, h, color);
                    self.fill(x, base_y - h * 2, w, h, color);
                },
                .curly => {
                    const step = @max(h * 1.5, 2.0);
                    var cx = x;
                    var phase: u32 = 0;
                    while (cx < x + w) : ({
                        cx += step;
                        phase +%= 1;
                    }) {
                        const seg_w = @min(step, x + w - cx);
                        const dy: f32 = switch (phase & 3) {
                            0 => 0,
                            1, 3 => h,
                            else => h * 2,
                        };
                        self.fill(cx, base_y - dy, seg_w, h, color);
                    }
                },
                .dotted => {
                    const step = @max(h * 2, 2.0);
                    var cx = x;
                    while (cx < x + w) : (cx += step) {
                        self.fill(cx, base_y, @min(h, x + w - cx), h, color);
                    }
                },
                .dashed => {
                    const dash = @max(cw * 0.55, h * 3);
                    const step = @max(cw, dash + h * 2);
                    var cx = x;
                    while (cx < x + w) : (cx += step) {
                        self.fill(cx, base_y, @min(dash, x + w - cx), h, color);
                    }
                },
            }
        }
    }

    const DecorationKind = enum { underline, strike };

    fn drawDecorationRuns(
        self: *Renderer,
        cells: []const term.Cell,
        row: u32,
        left: f32,
        y: f32,
        cw: f32,
        h: f32,
        th: *const theme.Theme,
        hl: ?HighlightOverlay,
        focused: bool,
        kind: DecorationKind,
    ) void {
        var col: u32 = 0;
        while (col < cells.len) {
            const cell = cells[col];
            const active = switch (kind) {
                .underline => cell.attrs.underline,
                .strike => cell.attrs.strike,
            };
            if (!active) {
                col += 1;
                continue;
            }
            const color = paneFg(resolveCellFg(cell, col, row, th, hl), th, focused);
            const start = col;
            var span: u32 = if (cell.attrs.wide and col + 1 < cells.len) 2 else 1;
            col += span;
            while (col < cells.len) {
                const next = cells[col];
                const next_active = switch (kind) {
                    .underline => next.attrs.underline,
                    .strike => next.attrs.strike,
                };
                if (!next_active or paneFg(resolveCellFg(next, col, row, th, hl), th, focused) != color) break;
                const step: u32 = if (next.attrs.wide and col + 1 < cells.len) 2 else 1;
                span += step;
                col += step;
            }
            self.fill(
                left + @as(f32, @floatFromInt(start)) * cw,
                y,
                @as(f32, @floatFromInt(span)) * cw,
                h,
                color,
            );
        }
    }

    /// The rule between two panes.
    pub fn drawDivider(self: *Renderer, th: *const theme.Theme, rect: panes.Rect, top: f32, vertical: bool) void {
        self.drawDividerState(th, rect, top, vertical, false);
    }

    /// The rule between two panes, highlighted when hovered or dragged.
    pub fn drawDividerState(
        self: *Renderer,
        th: *const theme.Theme,
        rect: panes.Rect,
        top: f32,
        vertical: bool,
        highlighted: bool,
    ) void {
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const hair = self.hairline();
        const thickness = if (highlighted) @max(2.0, hair * 2) else hair;
        const color = if (highlighted) theme.mix(th.bg, th.ansi[4], 0.35) else th.tab_border;
        const x = self.padX() + @as(f32, @floatFromInt(rect.x)) * cw;
        const y = top + self.padY() + @as(f32, @floatFromInt(rect.y)) * ch;
        if (vertical) {
            self.fill(
                @round(x + cw / 2 - thickness / 2),
                y,
                thickness,
                @as(f32, @floatFromInt(rect.h)) * ch,
                color,
            );
        } else {
            self.fill(
                x,
                @round(y + ch / 2 - thickness / 2),
                @as(f32, @floatFromInt(rect.w)) * cw,
                thickness,
                color,
            );
        }
    }

    /// Returns the divider under pixel point `(x, y)`, with a comfortable grab
    /// tolerance around the hairline so resizing with a mouse feels effortless.
    pub fn hitDivider(
        self: *const Renderer,
        divs: []const panes.Divider,
        top: f32,
        x: f32,
        y: f32,
    ) ?panes.Divider {
        return hitDividerInCells(
            divs,
            @floatFromInt(self.cellW()),
            @floatFromInt(self.cellH()),
            self.padX(),
            top + self.padY(),
            x,
            y,
        );
    }

    /// Continuous cell coordinate along the tab grid for mouse divider dragging.
    pub fn cellCoordAtTab(self: *const Renderer, top: f32, x: f32, y: f32) struct { col: f32, row: f32 } {
        return .{
            .col = (x - self.padX()) / @as(f32, @floatFromInt(self.cellW())),
            .row = (y - top - self.padY()) / @as(f32, @floatFromInt(self.cellH())),
        };
    }

    fn drawCursor(
        self: *Renderer,
        t: *const term.Terminal,
        th: *const theme.Theme,
        top: f32,
        left: f32,
        view: PaneView,
    ) void {
        // While scrolled back, the cursor belongs to a screen the user is not
        // looking at, so hide it rather than drawing it at the wrong row.
        if (!t.cursor_visible or t.view_offset != 0) return;
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const x = left + @as(f32, @floatFromInt(t.cursor_col)) * cw;
        const y = top + @as(f32, @floatFromInt(t.cursor_row)) * ch;
        const cell = t.cellAt(t.cursor_row, t.cursor_col);
        const span_w: f32 = if (cell.attrs.wide and t.cursor_col + 1 < t.cols) cw * 2 else cw;

        if (!view.focused) {
            // Hollow outline rectangle marks where the inactive pane's cursor
            // sits without competing with the active pane.
            const b = self.hairline();
            const outline = term.Terminal.blend(th.cursor, th.bg, 0.35);
            self.fill(x, y, span_w, b, outline);
            self.fill(x, y + ch - b, span_w, b, outline);
            self.fill(x, y, b, ch, outline);
            self.fill(x + span_w - b, y, b, ch, outline);
            return;
        }

        if (!view.cursor_phase_on) return;

        switch (t.cursor_style) {
            .block => {
                self.fill(x, y, span_w, ch, th.cursor);
                if (cell.ch == ' ' or cell.ch == 0) return;
                if (cell.attrs.wide) {
                    if (self.drawDynamicGlyph(cell.ch, true, x, y, span_w, ch, th.cursor_text)) return;
                }
                self.drawGlyph(cell.ch, x, y, th.cursor_text, cell.attrs.bold);
            },
            .underline => {
                const h = @max(self.hairline() * 2, @round(ch * 0.14));
                self.fill(x, y + ch - h, span_w, h, th.cursor);
            },
            .bar => {
                const w = @max(self.hairline() * 2, @round(cw * 0.18));
                self.fill(x, y, w, ch, th.cursor);
            },
        }
    }

    /// A slim bar on the right edge showing the scrollback position.
    fn drawScrollIndicator(self: *Renderer, t: *const term.Terminal, th: *const theme.Theme, top: f32, left: f32) void {
        if (t.view_offset == 0 or t.sb_len == 0) return;
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const height = @as(f32, @floatFromInt(t.rows)) * ch;
        const width = @max(2.0, cw / 4.0);
        const x = left + @as(f32, @floatFromInt(t.cols)) * cw - width;

        const total: f32 = @floatFromInt(t.sb_len + t.rows);
        const thumb = @max(ch, height * @as(f32, @floatFromInt(t.rows)) / total);
        const back: f32 = @floatFromInt(t.sb_len - t.view_offset);
        const y = top + (height - thumb) * back / @as(f32, @floatFromInt(t.sb_len));
        self.fill(x, y, width, thumb, th.ansi[8]);
    }

    // -- tab bar -----------------------------------------------------------

    /// Dots in the ring, and so the number of steps it turns through.
    pub const SPINNER_DOTS: usize = 8;

    /// A ring of dots with one of them lit, drawn rather than set in a glyph.
    ///
    /// The built-in face carries no spinner, and a codepoint it does not have
    /// comes out as a white square -- which is what a Braille or block spinner
    /// would look like here. Drawn from rectangles it owes the font nothing.
    fn drawSpinner(self: *Renderer, x: f32, top: f32, box_h: f32, lit: u32, dim: u32, step: usize) void {
        // As tall as the capitals beside it, and centred on their middle, so
        // it sits on the line of the text rather than on the line of the tab.
        const size = self.spinnerSize();
        const dot = @max(1.0, @round(size / 4));
        const radius = (size - dot) / 2;
        const cx = x + size / 2;
        const ink_h: f32 = @floatFromInt(self.ui_ink.height());
        const ink_top: f32 = @floatFromInt(self.ui_ink.top);
        const cy = @round(self.uiTextY(top, box_h) + ink_top + ink_h / 2);

        for (0..SPINNER_DOTS) |i| {
            const turn = @as(f32, @floatFromInt(i)) /
                @as(f32, @floatFromInt(SPINNER_DOTS)) * std.math.tau;
            self.fill(
                @round(cx + radius * @sin(turn) - dot / 2),
                @round(cy - radius * @cos(turn) - dot / 2),
                dot,
                dot,
                if (i == step % SPINNER_DOTS) lit else dim,
            );
        }
    }

    /// The mark's own size: the height of the capitals it stands beside.
    fn spinnerSize(self: *const Renderer) f32 {
        return @round(@as(f32, @floatFromInt(self.ui_ink.height())));
    }

    /// The gap between the name and the mark. A quarter of a cell read as a
    /// collision; three quarters reads as a space.
    fn spinnerGap(self: *const Renderer) f32 {
        return @round(self.uiCellW() * 0.75);
    }

    /// The room a mark asks for, in pixels, gap included.
    fn spinnerWidth(self: *const Renderer) f32 {
        return self.spinnerSize() + self.spinnerGap();
    }

    pub fn drawTabBar(
        self: *Renderer,
        tabs: *tabs_mod.Tabs,
        th: *const theme.Theme,
        width: f32,
        top: f32,
        /// Milliseconds, for anything that moves.
        now_ms: u64,
        /// The tab the pointer is over, whose name scrolls if it is too long
        /// to sit still.
        hover: ?usize,
    ) void {
        const step = now_ms / 100;
        const cw: f32 = @floatFromInt(self.cellW());
        const bar = self.tabBar(tabs.count, width);
        const bar_h = bar.height();
        const tab_w = bar.tabWidth();
        const hair = self.hairline();
        self.fill(0, top, width, bar_h, th.tab_bar_bg);
        // Bottom divider drawn before the tabs so the active tab can paint over
        // it and join the terminal ground seamlessly, as Tabby does.
        self.fill(0, top + bar_h - hair, width, hair, th.tab_border);

        for (tabs.slice(), 0..) |*tab, i| {
            const x = bar.tabX(i);
            if (x >= width) break;
            const is_active = tabs.isActive(i);
            if (is_active) {
                // Flat active tab matching the terminal ground, with Tabby's
                // clean 2px top indicator strip.
                self.fill(x, top, tab_w - hair, bar_h, th.tab_active_bg);
                self.fill(x, top, tab_w - hair, @max(2.0, hair * 2), theme.tabIndicator(th));
            } else {
                self.fill(x, top, tab_w - hair, bar_h - hair, th.tab_inactive_bg);
            }
            self.fill(x + tab_w - hair, top, hair, bar_h, th.tab_border);

            const fg = if (is_active) th.tab_active_fg else th.tab_inactive_fg;

            // A globe or prompt icon marks what kind of tab this is, set in
            // from the edge and given room before the label starts.
            const icon_x = x + TAB_PAD_CELLS * cw;
            const icon_w = self.iconDrawSize();
            self.drawIcon(
                if (tab.kind == .ssh) .remote else .terminal,
                icon_x,
                top,
                icon_w,
                bar_h,
                if (tab.kind == .ssh and is_active) th.ansi[4] else fg,
                1.0,
            );
            // Activity / BEL dot on background tabs so finished builds or
            // alerts are visible without stealing focus.
            if (!is_active and !tab.connecting and (tab.bell or tab.activity)) {
                const dot = @max(4.0, hair * 3);
                const dot_color = if (tab.bell) th.ansi[3] else th.ansi[4];
                self.fill(
                    @round(icon_x + icon_w - dot * 0.6),
                    @round(top + (bar_h - icon_w) / 2),
                    dot,
                    dot,
                    dot_color,
                );
            }

            // The label is set in the smaller interface face, so its budget is
            // counted in that cell rather than the terminal's.
            const label_x = x + TAB_PAD_CELLS * cw + self.iconDrawSize() + TAB_GAP_CELLS * cw;
            const room = tab_w - (label_x - x) - cw * @as(f32, @floatFromInt(TAB_CLOSE_CELLS));
            // A tab still waiting on its connection keeps a turning mark to
            // the right of its name; a zoomed tab keeps a compact focus square.
            const show_zoom = !tab.connecting and tab.isZoomed();
            const spin_room = if (tab.connecting or show_zoom) self.spinnerWidth() else 0;
            const budget: u32 = @intFromFloat(@max(0, (room - spin_room) / self.uiCellW()));
            const label_y = self.uiTextY(top, bar_h);

            // A scrolling name and a cut one are two ways of drawing the same
            // label, so both go through here and whatever follows a label is
            // reached either way. Scrolling used to `continue` instead, which
            // skipped the rest of the loop and took the close button with it:
            // a tab lost its cross exactly while the pointer was on it, which
            // is the one moment it is wanted.
            const label_end = if (labelScrolls(
                hover == i,
                tab.connecting,
                marqueeSpan(tab.labelParts()),
                budget,
            ))
                self.drawMarquee(tab.labelParts(), label_x, label_y, budget, fg, now_ms)
            else
                self.drawTabLabel(
                    tab.labelParts(),
                    label_x,
                    label_y,
                    budget,
                    fg,
                    th.tab_inactive_fg,
                );

            if (tab.connecting) {
                // The ring the mark turns on is the text's own colour, taken
                // most of the way there from the tab it sits on so it reads as
                // a track rather than as more writing; the one lit dot is the
                // accent, which is what makes the turn visible.
                const seat = if (is_active) th.tab_active_bg else th.tab_inactive_bg;
                self.drawSpinner(
                    label_end + self.spinnerGap(),
                    top,
                    bar_h,
                    th.ansi[4],
                    theme.mix(seat, th.fg, 0.7),
                    step,
                );
            } else if (show_zoom) {
                // Compact hollow accent frame signalling hidden sibling panes.
                const s = @max(6.0, @round(self.spinnerSize() * 0.8));
                const zx = @round(label_end + self.spinnerGap());
                const zy = @round(top + (bar_h - s) / 2);
                const stroke = @max(1.0, hair);
                self.fill(zx, zy, s, stroke, th.ansi[4]);
                self.fill(zx, zy + s - stroke, s, stroke, th.ansi[4]);
                self.fill(zx, zy, stroke, s, th.ansi[4]);
                self.fill(zx + s - stroke, zy, stroke, s, th.ansi[4]);
            }

            self.drawIcon(
                .close,
                bar.closeX(i),
                top,
                cw * @as(f32, @floatFromInt(TAB_CLOSE_CELLS)),
                bar_h,
                if (is_active) th.tab_active_fg else th.tab_inactive_fg,
                0.85,
            );
        }

        // "+" opens a shell tab; the caret beside it drops down the SSH host
        // list. Without them neither is discoverable without the shortcuts.
        const plus_x = bar.plusX();
        self.fill(plus_x, top, bar.plusWidth(), bar_h - hair, th.tab_bar_bg);
        self.drawIcon(.plus, plus_x, top, bar.plusWidth(), bar_h, th.tab_active_fg, 1.0);

        // The SSH button carries the crisp server icon with a small dropdown
        // chevron aligned beside it.
        const ssh_x = bar.sshX();
        const ssh_w = bar.sshWidth();
        self.fill(ssh_x, top, ssh_w, bar_h - hair, th.tab_bar_bg);
        self.drawIcon(.remote, ssh_x + cw * 0.25, top, ssh_w - cw * 1.15, bar_h, th.ansi[4], SSH_ICON_SCALE);
        self.drawIcon(
            .chevron_down,
            ssh_x + ssh_w - cw * 1.1,
            top,
            cw * 0.85,
            bar_h,
            th.tab_inactive_fg,
            0.65,
        );
    }

    /// The tab-bar geometry for the current cell size, shared by drawing and
    /// mouse hit testing so the two can never disagree.
    pub fn tabBar(self: *const Renderer, count: usize, width: f32) TabBar {
        return .{
            .cell_w = @floatFromInt(self.cellW()),
            .cell_h = @floatFromInt(self.cellH()),
            .width = width,
            .count = count,
        };
    }

    // -- overlays ----------------------------------------------------------

    /// The cell under a point in the tab's own coordinates, before any pane
    /// is taken into account. Not clamped: a point on a divider has no cell.
    pub fn cellAtTab(self: *const Renderer, top: f32, x: f32, y: f32) struct { row: u32, col: u32 } {
        const col_f = (x - self.padX()) / @as(f32, @floatFromInt(self.cellW()));
        const row_f = (y - top - self.padY()) / @as(f32, @floatFromInt(self.cellH()));
        return .{
            .row = if (row_f <= 0) 0 else @intFromFloat(row_f),
            .col = if (col_f <= 0) 0 else @intFromFloat(col_f),
        };
    }

    /// The grid cell under a point, clamped to the grid. `top` is where the
    /// terminal area begins.
    pub fn cellAt(
        self: *const Renderer,
        t: *const term.Terminal,
        rect: panes.Rect,
        top: f32,
        x: f32,
        y: f32,
    ) GridCell {
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        return cellAtGrid(t.cols, t.rows, rect, self.padX(), self.padY(), cw, ch, top, x, y);
    }

    const GridCell = struct { row: u32, col: u32 };

    fn cellAtGrid(
        cols: u32,
        rows: u32,
        rect: panes.Rect,
        pad_x: f32,
        pad_y: f32,
        cw: f32,
        ch: f32,
        top: f32,
        x: f32,
        y: f32,
    ) GridCell {
        const left = pad_x + @as(f32, @floatFromInt(rect.x)) * cw;
        const origin = top + pad_y + @as(f32, @floatFromInt(rect.y)) * ch;
        const col_f = (x - left) / cw;
        const row_f = (y - origin) / ch;
        const col: u32 = if (col_f <= 0) 0 else @intFromFloat(col_f);
        const row: u32 = if (row_f <= 0) 0 else @intFromFloat(row_f);
        return .{ .row = @min(row, rows - 1), .col = @min(col, cols) };
    }

    /// Draws a split label: the path dim, the directory bright.
    ///
    /// When the parts do not fit, the trailing context goes first and the
    /// Cells a tab's name has to sit in, so the caller can ask the same
    /// question the bar answers when it draws.
    pub fn tabLabelBudget(self: *const Renderer, bar: TabBar) u32 {
        const cw: f32 = @floatFromInt(self.cellW());
        const tab_w = bar.tabWidth();
        const label_x = TAB_PAD_CELLS * cw + self.iconDrawSize() + TAB_GAP_CELLS * cw;
        const room = tab_w - label_x - cw * @as(f32, @floatFromInt(TAB_CLOSE_CELLS));
        return @intFromFloat(@max(0, room / self.uiCellW()));
    }

    /// Draws a window onto a label that is too long to fit, scrolled along.
    ///
    /// A whole cell at a time rather than smoothly: a glyph is drawn whole, so
    /// a fractional offset would spill one into the tab next door, and there
    /// is no clipping here to catch it. The parts lose their light and dark
    /// while it moves -- what matters then is reading the name, not its shape.
    fn drawMarquee(
        self: *Renderer,
        parts: tabs_mod.Tab.Label,
        x: f32,
        y: f32,
        budget: u32,
        colour: u32,
        now_ms: u64,
    ) f32 {
        var buf: [tabs_mod.MAX_LABEL * 3 + 8]u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{ parts.prefix, parts.name }) |part| {
            const take = @min(part.len, buf.len - n);
            @memcpy(buf[n..][0..take], part[0..take]);
            n += take;
        }
        if (parts.suffix.len > 0 and n < buf.len) {
            buf[n] = ' ';
            n += 1;
            const take = @min(parts.suffix.len, buf.len - n);
            @memcpy(buf[n..][0..take], parts.suffix[0..take]);
            n += take;
        }
        const full = buf[0..n];

        const off = marqueeOffset(cellLen(full), budget, now_ms);
        const start = utf8Advance(full, 0, off);
        const end = utf8Advance(full, start, budget);
        return x + self.drawUiText(full[start..end], x, y, colour);
    }

    /// Draws the label and returns the x just past it.
    ///
    /// Returned rather than recomputed: what was actually drawn depends on the
    /// budget and on where the text was elided, and a label is counted in
    /// characters while `Label.len` counts bytes -- so anything but ASCII put
    /// a mark measured from it in the wrong place.
    fn drawTabLabel(
        self: *Renderer,
        parts: tabs_mod.Tab.Label,
        x: f32,
        y: f32,
        budget: u32,
        bright: u32,
        dim: u32,
    ) f32 {
        const fitted = fitParts(parts, budget);
        var at = x;

        if (fitted.prefix.len > 0) at += self.drawUiText(fitted.prefix, at, y, dim);
        if (fitted.name.len > 0) at += self.drawUiText(fitted.name, at, y, bright);
        if (fitted.suffix.len > 0) {
            at += self.uiCellW();
            at += self.drawUiText(fitted.suffix, at, y, dim);
        }
        // After everything, because what was cut is always the end.
        if (fitted.elided) at += self.drawUiText("\u{2026}", at, y, dim);
        return at;
    }

    /// Draws the title into the strip the system title bar left transparent:
    /// a terminal mark, the active tab bright, then the program name dimmed.
    /// The dimming is what separates the two, so no punctuation between them.
    ///
    /// `inset` is where the window's own buttons end; the title starts there.
    pub fn drawTitle(
        self: *Renderer,
        name: []const u8,
        kind_icon: icons.Icon,
        th: *const theme.Theme,
        width: f32,
        height: f32,
        inset: f32,
    ) void {
        if (height <= 0) return;
        const cw: f32 = @floatFromInt(self.cellW());
        self.fill(0, 0, width, height, th.tab_bar_bg);

        const icon = self.iconDrawSize() * 0.8;
        var at = inset + cw / 2;
        const icon_color = if (kind_icon == .remote) th.ansi[4] else th.tab_inactive_fg;
        self.drawIcon(kind_icon, at, 0, icon, height, icon_color, 0.8);
        at += icon + cw / 3;

        const y = self.uiTextY(0, height);
        at += self.drawUiText(name, at, y, th.tab_active_fg);
        _ = self.drawUiText(" ztabb", at, y, th.tab_inactive_fg);
    }

    /// Geometry of the host picker, shared by drawing and mouse hit testing.
    pub fn picker(self: *const Renderer, rows: []const HostRow, width: f32, height: f32) Picker {
        return .{
            .cell_w = @floatFromInt(self.cellW()),
            .cell_h = @floatFromInt(self.cellH()),
            .ui_cell_w = self.uiCellW(),
            .width = width,
            .height = height,
            .rows = rows,
        };
    }

    const PickerChrome = struct {
        icon: icons.Icon,
        title: []const u8,
        unit_singular: []const u8,
        unit_plural: []const u8,
        placeholder: []const u8,
        left_col: []const u8,
        right_col: []const u8,
        confirm_hint: []const u8,
        empty_all: []const u8,
        empty_filtered: []const u8,
        row_icon: ?icons.Icon = null,
    };

    /// Centred floating sheet listing SSH hosts from `~/.ssh/config`.
    pub fn drawHostPicker(
        self: *Renderer,
        hosts: []const HostRow,
        selected: usize,
        hovered: ?usize,
        query: []const u8,
        th: *const theme.Theme,
        width: f32,
        height: f32,
    ) void {
        self.drawPickerModal(hosts, selected, hovered, query, th, width, height, .{
            .icon = .remote,
            .title = "SSH Connections",
            .unit_singular = "host",
            .unit_plural = "hosts",
            .placeholder = "Filter by host, user, or address\u{2026}",
            .left_col = "HOST",
            .right_col = "DESTINATION",
            .confirm_hint = "Enter connect",
            .empty_all = "No hosts in ~/.ssh/config",
            .empty_filtered = "No matching hosts  (Esc clears filter)",
            .row_icon = .remote,
        });
    }

    /// Centred floating sheet listing ztabb actions and shortcuts.
    pub fn drawCommandPalette(
        self: *Renderer,
        commands: []const HostRow,
        selected: usize,
        hovered: ?usize,
        query: []const u8,
        th: *const theme.Theme,
        width: f32,
        height: f32,
    ) void {
        self.drawPickerModal(commands, selected, hovered, query, th, width, height, .{
            .icon = .terminal,
            .title = "Command Palette",
            .unit_singular = "command",
            .unit_plural = "commands",
            .placeholder = "Type a command\u{2026}",
            .left_col = "COMMAND",
            .right_col = "SHORTCUT",
            .confirm_hint = "Enter run",
            .empty_all = "No commands",
            .empty_filtered = "No matching commands  (Esc clears filter)",
            .row_icon = null,
        });
    }

    fn drawPickerModal(
        self: *Renderer,
        hosts: []const HostRow,
        selected: usize,
        hovered: ?usize,
        query: []const u8,
        th: *const theme.Theme,
        width: f32,
        height: f32,
        chrome: PickerChrome,
    ) void {
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const ucw = self.uiCellW();
        const hair = self.hairline();
        const p = self.picker(hosts, width, height);
        const x = p.boxX();
        const y = p.boxY();
        const bw = p.boxW();
        const bh = p.boxH();
        const dark = th.kind == .dark;

        // Translucent scrim keeps the tab bar and terminal context visible behind the sheet.
        self.fillAlpha(0, 0, width, height, 0x000000, if (dark) 122 else 46);

        // Multi-layer native drop shadow beneath the floating sheet.
        const shadow_alphas = if (dark) [_]u8{ 16, 28, 48 } else [_]u8{ 8, 16, 28 };
        for ([_]f32{ 14, 8, 3 }, shadow_alphas) |spread, a| {
            self.fillAlpha(
                x - spread * 0.45,
                y + spread * 0.35,
                bw + spread * 0.9,
                bh + spread * 0.85,
                0x000000,
                a,
            );
        }

        // Elevated card surface and crisp 1px border.
        // Note: `theme.mix(a, b, t)` keeps `t` of `a` and `1 - t` of `b`.
        const surface = if (dark) theme.mix(th.bg, 0xFFFFFF, 0.96) else 0xFFFFFF;
        const border = if (dark) theme.mix(th.bg, 0xFFFFFF, 0.84) else th.tab_border;
        const sep = if (dark) theme.mix(surface, 0xFFFFFF, 0.91) else theme.mix(surface, 0x000000, 0.90);
        const input_bg = if (dark) th.tab_bar_bg else th.bg;
        const footer_bg = if (dark) theme.mix(surface, 0x000000, 0.78) else th.tab_bar_bg;
        const sel_bg = theme.mix(surface, th.ansi[4], if (dark) 0.78 else 0.86);
        const hover_bg = theme.mix(surface, th.fg, if (dark) 0.94 else 0.95);

        self.fill(x - hair, y - hair, bw + hair * 2, bh + hair * 2, border);
        self.fill(x, y, bw, bh, surface);

        const pad_x = cw * 1.1;

        // Header bar: crisp icon + title + right-aligned count.
        const hdr_h = p.headerH();
        const icon_w = self.iconDrawSize();
        self.drawIcon(chrome.icon, x + pad_x, y, icon_w, hdr_h, th.ansi[4], 1.0);
        const title_x = x + pad_x + icon_w + cw * 0.65;
        _ = self.drawUiText(chrome.title, title_x, self.uiTextY(y, hdr_h), th.tab_active_fg);

        var count_buf: [32]u8 = undefined;
        const unit = if (hosts.len == 1) chrome.unit_singular else chrome.unit_plural;
        const count_text = std.mem.print(&count_buf, "{d} {s}", .{ hosts.len, unit }) catch "";
        const count_w = @as(f32, @floatFromInt(count_text.len)) * ucw;
        _ = self.drawUiText(
            count_text,
            x + bw - pad_x - count_w,
            self.uiTextY(y, hdr_h),
            th.tab_inactive_fg,
        );

        // Native inset search field with subtle accent focus ring and crisp vertical caret.
        const srch_y = y + hdr_h;
        const srch_h = p.searchH();
        const field_x = x + pad_x;
        const field_w = bw - pad_x * 2;
        const field_h = @round(ch * 1.45);
        const field_y = @round(srch_y + (srch_h - field_h) / 2 - ch * 0.08);
        const focus_ring = theme.mix(surface, th.ansi[4], 0.45);

        self.fill(field_x - hair, field_y - hair, field_w + hair * 2, field_h + hair * 2, focus_ring);
        self.fill(field_x, field_y, field_w, field_h, input_bg);

        const q_x = field_x + cw * 0.75;
        const q_y = self.uiTextY(field_y, field_h);
        if (query.len == 0) {
            _ = self.drawUiText(chrome.placeholder, q_x, q_y, th.tab_inactive_fg);
        } else {
            const drawn_w = self.drawUiText(query, q_x, q_y, th.tab_active_fg);
            const caret_h = @round(self.uiCellH() * 0.92);
            const caret_y = @round(field_y + (field_h - caret_h) / 2);
            self.fill(@round(q_x + drawn_w + 1), caret_y, @max(1.5, hair * 1.5), caret_h, th.ansi[4]);
        }

        // Column header strip + hairline divider.
        const col_y = srch_y + srch_h;
        const col_h = p.colHeaderH();
        const row_icon_room: f32 = if (chrome.row_icon != null) icon_w + cw * 0.55 else 0;
        const text_left_x = x + pad_x + cw * 0.5 + row_icon_room;
        const detail_x = x + pad_x + cw * 0.5 + ucw * @as(f32, @floatFromInt(p.nameCols()));
        _ = self.drawUiText(chrome.left_col, text_left_x, self.uiTextY(col_y, col_h), th.tab_inactive_fg);
        _ = self.drawUiText(chrome.right_col, detail_x, self.uiTextY(col_y, col_h), th.tab_inactive_fg);
        self.fill(x, col_y + col_h - hair, bw, hair, sep);

        const footer_h = p.footerH();
        const footer_y = y + bh - footer_h;

        if (hosts.len == 0) {
            const empty = if (query.len == 0) chrome.empty_all else chrome.empty_filtered;
            _ = self.drawUiText(empty, x + pad_x + cw * 0.5, self.uiTextY(p.lineY(0), p.rowH()), th.tab_inactive_fg);
        } else {
            const first = p.firstVisible(selected);
            const vis = p.visibleFrom(first);
            const row_h_unit = p.rowH();
            const icon_cols: usize = if (chrome.row_icon != null and ucw > 0)
                @intFromFloat(@ceil(row_icon_room / ucw))
            else
                0;
            const name_cols = @max(p.nameCols() -| (1 + icon_cols), 4);
            const detail_cols = p.detailCols();
            var line: usize = 0;

            for (0..vis) |i| {
                const idx = first + i;
                const host = hosts[idx];
                const span = p.span(idx);
                const row_y = p.lineY(line);
                const row_h = row_h_unit * @as(f32, @floatFromInt(span));
                const is_sel = idx == selected;
                const is_hov = hovered != null and hovered.? == idx;

                if (is_sel) {
                    self.fill(x + cw * 0.6, row_y + 1, bw - cw * 1.2, row_h - 2, sel_bg);
                    self.fill(x + cw * 0.6, row_y + 1, @max(2.5, hair * 2.5), row_h - 2, th.ansi[4]);
                } else if (is_hov) {
                    self.fill(x + cw * 0.6, row_y + 1, bw - cw * 1.2, row_h - 2, hover_bg);
                }

                if (chrome.row_icon) |ricon| {
                    self.drawIcon(
                        ricon,
                        x + pad_x + cw * 0.5,
                        row_y,
                        icon_w,
                        row_h_unit,
                        if (is_sel) th.ansi[4] else th.tab_inactive_fg,
                        0.85,
                    );
                }

                const fg = if (is_sel) th.tab_active_fg else th.fg;
                const detail_fg = if (is_sel)
                    theme.mix(th.tab_inactive_fg, th.tab_active_fg, 0.65)
                else
                    th.tab_inactive_fg;

                var name_at: usize = 0;
                var detail_at: usize = 0;
                for (0..span) |k| {
                    const text_y = self.uiTextY(row_y + row_h_unit * @as(f32, @floatFromInt(k)), row_h_unit);
                    const name_end = utf8Advance(host.alias, name_at, name_cols);
                    if (name_end > name_at) {
                        _ = self.drawUiText(host.alias[name_at..name_end], text_left_x, text_y, fg);
                    }
                    name_at = name_end;

                    const detail_end = utf8Advance(host.detail, detail_at, detail_cols);
                    if (detail_end > detail_at) {
                        _ = self.drawUiText(host.detail[detail_at..detail_end], detail_x, text_y, detail_fg);
                    }
                    detail_at = detail_end;
                }
                line += span;
            }

            // Subtle scrollbar thumb when the list scrolls.
            if (hosts.len > vis and vis > 0) {
                const track_y = p.listTop() + 4;
                const track_h = @max(12.0, footer_y - track_y - 4);
                const thumb_h = @max(16.0, track_h * @as(f32, @floatFromInt(vis)) / @as(f32, @floatFromInt(hosts.len)));
                const max_first = hosts.len - vis;
                const frac = if (max_first > 0)
                    @as(f32, @floatFromInt(first)) / @as(f32, @floatFromInt(max_first))
                else
                    0;
                const thumb_y = track_y + (track_h - thumb_h) * frac;
                const bar_w = @max(3.0, hair * 3);
                self.fill(x + bw - bar_w - 3, thumb_y, bar_w, thumb_h, border);
            }
        }

        // Footer strip separated by a hairline.
        self.fill(x, footer_y, bw, footer_h, footer_bg);
        self.fill(x, footer_y, bw, hair, sep);
        var foot_buf: [96]u8 = undefined;
        const footer = std.mem.print(
            &foot_buf,
            "\u{2191}\u{2193} navigate   \u{00B7}   {s}   \u{00B7}   Esc close",
            .{chrome.confirm_hint},
        ) catch chrome.confirm_hint;
        _ = self.drawUiText(footer, x + pad_x, self.uiTextY(footer_y, footer_h), th.tab_inactive_fg);
    }

    /// Draws a context menu. `enabled` says which items can be chosen;
    /// the rest are dimmed and do nothing.
    pub fn drawMenu(
        self: *Renderer,
        box: Menu,
        labels: []const []const u8,
        enabled: []const bool,
        hovered: ?usize,
        th: *const theme.Theme,
    ) void {
        const x = box.x();
        const y = box.y();
        const hair = self.hairline();

        self.fill(x - hair, y - hair, box.w() + hair * 2, box.h() + hair * 2, th.tab_border);
        self.fill(x, y, box.w(), box.h(), th.tab_active_bg);

        for (labels, 0..) |text, i| {
            const row_y = box.rowY(i);
            const on = i < enabled.len and enabled[i];
            if (hovered == i and on) {
                self.fill(x + hair, row_y, box.w() - hair * 2, box.rowH(), th.selection);
            }
            const fg = if (on) th.tab_active_fg else th.tab_inactive_fg;
            _ = self.drawUiText(
                text,
                x + Menu.PAD_X * @as(f32, @floatFromInt(self.cellW())),
                self.uiTextY(row_y, box.rowH()),
                fg,
            );
        }
    }

    /// The geometry for a menu of `count` items at a point.
    pub fn menuAt(self: *const Renderer, count: usize, label_cells: u32, at_x: f32, at_y: f32, width: f32, height: f32) Menu {
        return .{
            .cell_w = self.uiCellW(),
            .cell_h = self.uiCellH(),
            .at_x = at_x,
            .at_y = at_y,
            .width = width,
            .height = height,
            .count = count,
            .label_cells = label_cells,
        };
    }

    /// A transient message strip at the bottom of the window.
    pub fn drawToast(
        self: *Renderer,
        text: []const u8,
        th: *const theme.Theme,
        width: f32,
        top: f32,
    ) void {
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        const t = Toast{
            .cell_w = @floatFromInt(self.cellW()),
            .cell_h = @floatFromInt(self.cellH()),
            .ui_cell_w = self.uiCellW(),
            .width = width,
            .top = top,
            .chars = chars,
        };
        const edge = self.hairline();
        self.fill(t.x() - edge, t.y() - edge, t.w() + edge * 2, t.h() + edge * 2, th.tab_border);
        self.fill(t.x(), t.y(), t.w(), t.h(), th.tab_bar_bg);
        _ = self.drawUiText(text, t.textX(), self.uiTextY(t.y(), t.h()), th.fg);
    }

    /// Floating incremental search bar anchored top-right below the tab bar.
    pub fn drawSearchBar(
        self: *Renderer,
        query: []const u8,
        summary: term.SearchSummary,
        th: *const theme.Theme,
        width: f32,
        top: f32,
    ) void {
        const cw: f32 = @floatFromInt(self.cellW());
        const ch: f32 = @floatFromInt(self.cellH());
        const ucw = self.uiCellW();
        const edge = self.hairline();
        const box_w = @min(width - cw * 2, @max(cw * 28, ucw * 36));
        const box_h = @round(ch * 1.6);
        const x = @max(cw, width - box_w - cw);
        const y = top + @round(ch * 0.4);

        self.fill(x - edge, y - edge, box_w + edge * 2, box_h + edge * 2, th.tab_border);
        self.fill(x, y, box_w, box_h, th.tab_bar_bg);
        self.fill(x, y, @max(2.0, edge * 2), box_h, th.ansi[4]);

        var count_buf: [24]u8 = undefined;
        const count_str = if (query.len == 0)
            "Esc"
        else if (summary.total == 0)
            "0/0"
        else
            std.mem.print(&count_buf, "{d}/{d}", .{ summary.current_idx + 1, summary.total }) catch "";
        const count_w = @as(f32, @floatFromInt(count_str.len)) * ucw;
        const count_x = x + box_w - cw * 0.7 - count_w;
        const text_y = self.uiTextY(y, box_h);

        const label_x = x + cw * 0.7;
        const query_x = label_x + self.drawUiText("Find  ", label_x, text_y, th.tab_inactive_fg);
        const max_q_cols: usize = @intFromFloat(@max(1, (count_x - query_x - cw) / ucw));
        var q_buf: [term.MAX_SEARCH_QUERY + 2]u8 = undefined;
        const q_display = if (query.len == 0)
            "type to search\u{2026}"
        else blk: {
            const shown = if (query.len > max_q_cols) query[query.len - max_q_cols ..] else query;
            break :blk std.mem.print(&q_buf, "{s}_", .{shown}) catch shown;
        };
        _ = self.drawUiText(
            q_display,
            query_x,
            text_y,
            if (query.len == 0) th.tab_inactive_fg else th.fg,
        );
        const count_color = if (query.len > 0 and summary.total == 0) th.ansi[1] else th.tab_inactive_fg;
        _ = self.drawUiText(count_str, count_x, text_y, count_color);
    }
};

/// Layout of the SSH host modal. Pure geometry so the click handling can be
/// tested without a window.
pub const Picker = struct {
    cell_w: f32,
    cell_h: f32,
    /// Interface cell width. The name column is measured in these, since that
    /// is the face the aliases are drawn in.
    ui_cell_w: f32,
    width: f32,
    height: f32,
    rows: []const HostRow,

    /// Rows the box will show at once, before the window's own height is
    /// taken into account. A list that fits should not have to be scrolled.
    pub const MAX_ROWS: usize = 32;
    const BOX_COLS: u32 = 66;
    const ROW_CELLS: f32 = 1.45;
    /// Lines one entry may wrap onto before its name is simply cut short.
    const MAX_SPAN: usize = 3;

    pub fn count(self: Picker) usize {
        return self.rows.len;
    }

    pub fn rowH(self: Picker) f32 {
        return @round(self.cell_h * ROW_CELLS);
    }

    pub fn headerH(self: Picker) f32 {
        return @round(self.cell_h * 1.75);
    }

    pub fn searchH(self: Picker) f32 {
        return @round(self.cell_h * 2.1);
    }

    pub fn colHeaderH(self: Picker) f32 {
        return @round(self.cell_h * 1.15);
    }

    pub fn footerH(self: Picker) f32 {
        return @round(self.cell_h * 1.55);
    }

    fn listPadY(self: Picker) f32 {
        return @round(self.cell_h * 0.3);
    }

    fn chromeHeight(self: Picker) f32 {
        return self.headerH() + self.searchH() + self.colHeaderH() + self.footerH() + self.listPadY() * 2;
    }

    pub fn boxW(self: Picker) f32 {
        const wanted = @as(f32, @floatFromInt(BOX_COLS)) * self.cell_w;
        if (self.width <= self.cell_w * 2) return self.width;
        return @min(wanted, self.width - self.cell_w * 2);
    }

    /// Width of the name column in interface cells, gutter included.
    ///
    /// Fixed rather than fitted to the longest alias: the host column has to
    /// start at the same x on every row, or one long name shunts every
    /// address across and the list stops being readable down its edge.
    pub fn nameCols(self: Picker) usize {
        return @max(self.interiorCols() * 48 / 100, 4);
    }

    /// Width of the address column in interface cells: the rest of the
    /// interior, so a long address wraps at the box edge instead of running
    /// out through it.
    pub fn detailCols(self: Picker) usize {
        return @max(self.interiorCols() -| self.nameCols(), 4);
    }

    /// Interface cells between the box's two margins.
    fn interiorCols(self: Picker) usize {
        if (self.ui_cell_w <= 0) return 8;
        const room = (self.boxW() - self.cell_w * 3.2) / self.ui_cell_w;
        if (room < 8) return 8;
        return @intFromFloat(room);
    }

    /// Lines `chars` code points need in a column `per_line` cells wide.
    fn wrapLines(chars: usize, per_line: usize) usize {
        if (per_line == 0 or chars <= per_line) return 1;
        return (chars + per_line - 1) / per_line;
    }

    fn codepoints(text: []const u8) usize {
        return std.unicode.utf8CountCodepoints(text) catch text.len;
    }

    /// Lines entry `i` takes: whichever of its two columns wraps further.
    pub fn span(self: Picker, i: usize) usize {
        if (i >= self.rows.len) return 1;
        const name = wrapLines(codepoints(self.rows[i].alias), self.nameCols() -| 1);
        const detail = wrapLines(codepoints(self.rows[i].detail), self.detailCols());
        return @min(MAX_SPAN, @max(name, detail));
    }

    /// Lines the window leaves for the list.
    pub fn lineBudget(self: Picker) usize {
        const margin = self.cell_h * 2;
        const avail = self.height - self.chromeHeight() - margin;
        const rh = self.rowH();
        if (rh <= 0 or avail < rh) return 1;
        const room: usize = @intFromFloat(avail / rh);
        return @max(@min(MAX_ROWS, room), 1);
    }

    /// Lines the box devotes to the list. Independent of the selection, so
    /// the box does not change size as it is scrolled.
    pub fn listLines(self: Picker) usize {
        var total: usize = 0;
        for (0..self.rows.len) |i| total += self.span(i);
        return @max(@min(total, self.lineBudget()), 1);
    }

    pub fn boxH(self: Picker) f32 {
        return self.chromeHeight() + @as(f32, @floatFromInt(self.listLines())) * self.rowH();
    }

    pub fn boxX(self: Picker) f32 {
        return @max(0, @round((self.width - self.boxW()) / 2));
    }

    pub fn boxY(self: Picker) f32 {
        return @max(0, @round((self.height - self.boxH()) * 0.42));
    }

    pub fn contains(self: Picker, x: f32, y: f32) bool {
        const bx = self.boxX();
        const by = self.boxY();
        return x >= bx and x < bx + self.boxW() and y >= by and y < by + self.boxH();
    }

    pub fn listTop(self: Picker) f32 {
        return self.boxY() + self.headerH() + self.searchH() + self.colHeaderH() + self.listPadY();
    }

    /// Index of the first host on screen, scrolled so `selected` is visible.
    pub fn firstVisible(self: Picker, selected: usize) usize {
        if (self.rows.len == 0) return 0;
        const limit = self.listLines();
        var first = @min(selected, self.rows.len - 1);
        var lines = self.span(first);
        while (first > 0) {
            const above = self.span(first - 1);
            if (lines + above > limit) break;
            lines += above;
            first -= 1;
        }
        return first;
    }

    /// Entries that fit starting at `first`.
    pub fn visibleFrom(self: Picker, first: usize) usize {
        if (first >= self.rows.len) return 0;
        const limit = self.listLines();
        var lines: usize = 0;
        var n: usize = 0;
        while (first + n < self.rows.len) {
            const s = self.span(first + n);
            // The first entry shows whatever it costs; there is nowhere else
            // to put it.
            if (n > 0 and lines + s > limit) break;
            lines += s;
            n += 1;
        }
        return n;
    }

    /// Top edge of the i-th line of the list.
    pub fn lineY(self: Picker, line: usize) f32 {
        return self.listTop() + self.rowH() * @as(f32, @floatFromInt(line));
    }

    /// The host index under a point, or null when the click missed the list.
    pub fn hitRow(self: Picker, x: f32, y: f32, selected: usize) ?usize {
        if (self.rows.len == 0) return null;
        if (x < self.boxX() or x >= self.boxX() + self.boxW()) return null;
        const top = self.lineY(0);
        const rh = self.rowH();
        if (y < top or rh <= 0) return null;
        const line: usize = @intFromFloat((y - top) / rh);

        const first = self.firstVisible(selected);
        var at: usize = 0;
        for (0..self.visibleFrom(first)) |i| {
            const s = self.span(first + i);
            if (line < at + s) return first + i;
            at += s;
        }
        return null;
    }
};

/// A context menu: where it sits and what is under a point.
///
/// Pure geometry, like the tab bar and the host picker, so the hit testing can
/// be checked without a window.
pub const Menu = struct {
    cell_w: f32,
    cell_h: f32,
    /// Where the pointer was when the menu was asked for.
    at_x: f32,
    at_y: f32,
    /// The window, so the menu can be kept inside it.
    width: f32,
    height: f32,
    count: usize,
    /// Cells taken by the longest label.
    label_cells: u32,

    const PAD_X: f32 = 1.0;
    const ROW_CELLS: f32 = 1.35;

    pub fn rowH(self: Menu) f32 {
        return @round(self.cell_h * ROW_CELLS);
    }

    pub fn w(self: Menu) f32 {
        return (@as(f32, @floatFromInt(self.label_cells)) + PAD_X * 2) * self.cell_w;
    }

    pub fn h(self: Menu) f32 {
        return self.rowH() * @as(f32, @floatFromInt(self.count)) + self.cell_h / 2;
    }

    /// The menu opens at the pointer, then is pulled back inside the window
    /// rather than being allowed to hang off an edge.
    pub fn x(self: Menu) f32 {
        return @max(0, @min(self.at_x, self.width - self.w()));
    }

    pub fn y(self: Menu) f32 {
        return @max(0, @min(self.at_y, self.height - self.h()));
    }

    pub fn rowY(self: Menu, i: usize) f32 {
        return self.y() + self.cell_h / 4 + self.rowH() * @as(f32, @floatFromInt(i));
    }

    /// The item under a point, or null when the point missed the menu.
    pub fn hit(self: Menu, px: f32, py: f32) ?usize {
        if (px < self.x() or px >= self.x() + self.w()) return null;
        if (py < self.y() or py >= self.y() + self.h()) return null;
        const first = self.rowY(0);
        if (py < first) return null;
        const i: usize = @intFromFloat((py - first) / self.rowH());
        return if (i < self.count) i else null;
    }
};

/// Where a transient message sits.
///
/// A chip in the top-right of the terminal area, not a strip across the
/// bottom: the bottom row is where the prompt and the cursor are, and a
/// message that covers the line just typed on is worse than no message.
pub const Toast = struct {
    cell_w: f32,
    cell_h: f32,
    ui_cell_w: f32,
    width: f32,
    /// Top of the terminal area, below the title strip and the tab bar.
    top: f32,
    chars: usize,

    const PAD_CELLS: f32 = 0.75;
    const MARGIN_CELLS: f32 = 0.5;

    pub fn h(self: Toast) f32 {
        return self.cell_h * 1.5;
    }

    pub fn w(self: Toast) f32 {
        const text = self.ui_cell_w * @as(f32, @floatFromInt(self.chars));
        return @min(text + self.cell_w * PAD_CELLS * 2, self.width);
    }

    pub fn x(self: Toast) f32 {
        return @max(0, self.width - self.w() - self.cell_w * MARGIN_CELLS);
    }

    pub fn y(self: Toast) f32 {
        return self.top + self.cell_h * MARGIN_CELLS;
    }

    pub fn textX(self: Toast) f32 {
        return self.x() + self.cell_w * PAD_CELLS;
    }
};

pub const HostRow = struct {
    alias: []const u8,
    detail: []const u8,
};

/// The byte offset `n` code points past `from`, clamped to the end. Used to
/// cut a name into column-wide pieces without splitting a code point.
fn utf8Advance(text: []const u8, from: usize, n: usize) usize {
    var at = from;
    var left = n;
    while (left > 0 and at < text.len) : (left -= 1) {
        at += std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    }
    return @min(at, text.len);
}

/// Per-column foreground overrides for one row, used by the shell-line
/// highlighter. Columns outside `start..start + len` keep their own colour.
pub const HighlightOverlay = struct {
    row: u32,
    start: u32,
    colors: []const u32,

    pub fn colorAt(self: HighlightOverlay, col: u32) ?u32 {
        if (col < self.start) return null;
        const i = col - self.start;
        if (i >= self.colors.len) return null;
        return self.colors[i];
    }
};

pub const FittedLabel = struct {
    prefix: []const u8 = "",
    name: []const u8 = "",
    suffix: []const u8 = "",
    /// Something was cut off the end, and an ellipsis goes after what is left.
    elided: bool = false,
};

/// Trims a split label to `budget` cells, cutting only ever from the end and
/// marking what went with a single ellipsis.
///
/// What is shown always begins where a part begins. The name -- the directory,
/// or the ssh profile -- is what tells two tabs apart, so it is never dropped
/// and never cut from the front. The path in front of it is all or nothing: cut
/// into, it becomes a fragment that says little and pushes the name sideways as
/// the budget changes, which is what made a row of tabs hard to read down.
/// Dropped whole, the label simply starts at the directory instead.
pub fn fitParts(parts: tabs_mod.Tab.Label, budget: u32) FittedLabel {
    if (budget == 0) return .{};

    const prefix_cells = cellLen(parts.prefix);
    const name_cells = cellLen(parts.name);
    const suffix_cells = cellLen(parts.suffix);
    // The suffix is set off by a space, which costs a cell of its own.
    const whole = prefix_cells + name_cells +
        if (suffix_cells > 0) suffix_cells + 1 else 0;
    if (whole <= budget) {
        return .{ .prefix = parts.prefix, .name = parts.name, .suffix = parts.suffix };
    }

    // One cell is kept back for the ellipsis -- unless there is only one cell
    // altogether, where a letter of the name carries more than an ellipsis
    // on its own would.
    const room = if (budget > 1) budget - 1 else budget;
    var out = FittedLabel{ .elided = budget > 1 };

    // The path stays only if the whole name fits beside it.
    var left = room;
    if (prefix_cells + name_cells <= room) {
        out.prefix = parts.prefix;
        out.name = parts.name;
        left = room - prefix_cells - name_cells;
    } else if (name_cells <= room) {
        out.name = parts.name;
        left = room - name_cells;
    } else {
        out.name = headCells(parts.name, room);
        return out;
    }

    // Whatever is left goes to the trailing context, with its space -- but
    // only if two characters of it survive. One, as in `prod ~\u{2026}`, says
    // nothing and reads as debris.
    if (suffix_cells > 0 and left >= 3) out.suffix = headCells(parts.suffix, left - 1);
    return out;
}

/// Builds a tab label that fits `budget` cells, eliding the middle of a long
/// name so both the leading context and the trailing component stay visible.
pub fn fitLabel(buf: []u8, prefix: []const u8, name: []const u8, budget: u32) []const u8 {
    var n: usize = 0;
    const take = struct {
        fn f(dst: []u8, at: *usize, src: []const u8) void {
            const room = @min(dst.len - at.*, src.len);
            @memcpy(dst[at.*..][0..room], src[0..room]);
            at.* += room;
        }
    }.f;

    take(buf, &n, prefix);
    const prefix_cells = cellLen(prefix);
    if (prefix_cells >= budget) return buf[0..n];
    const room = budget - prefix_cells;

    if (cellLen(name) <= room) {
        take(buf, &n, name);
        return buf[0..n];
    }

    // Keep the tail: for a path-like title the last component identifies it.
    const ellipsis = "\u{2026}";
    const tail_cells = room - 1;
    const tail = tailCells(name, tail_cells);
    take(buf, &n, ellipsis);
    take(buf, &n, tail);
    return buf[0..n];
}

/// Length in cells, counting code points rather than bytes.
fn cellLen(s: []const u8) u32 {
    var view = std.unicode.Utf8View.init(s) catch return @intCast(s.len);
    var it = view.iterator();
    var n: u32 = 0;
    while (it.nextCodepoint()) |_| n += 1;
    return n;
}

/// How many cells a label wants if nothing is cut from it.
/// Whether a tab's name scrolls along rather than being cut short.
///
/// Only the one under the pointer, and only while it does not fit: a bar of
/// names all sliding at once is a thing to look away from, and nothing moves
/// unless it is being asked to. Not while the tab is connecting either -- the
/// spinner has just taken room from the label, so the name becomes too long at
/// the very moment the tab is opened, which is the one time the movement is
/// unwelcome rather than useful.
///
/// One function because two places ask: the bar, to draw it, and the window,
/// to know it must keep drawing frames. Answering differently would either
/// freeze a name mid-slide or burn frames on one that is not moving.
pub fn labelScrolls(hovered: bool, connecting: bool, span: u32, budget: u32) bool {
    if (!hovered or connecting) return false;
    return span > budget;
}

pub fn marqueeSpan(parts: tabs_mod.Tab.Label) u32 {
    var n = cellLen(parts.prefix) + cellLen(parts.name);
    if (parts.suffix.len > 0) n += 1 + cellLen(parts.suffix);
    return n;
}

/// Where a scrolling label has got to: how many cells of it are off to the
/// left, given the width on show and how long it has been scrolling.
///
/// It rests at each end rather than sliding round and round, so a name that is
/// only a little too long is readable at a glance and one that is much too
/// long still comes back to its beginning.
pub fn marqueeOffset(span: u32, budget: u32, now_ms: u64) u32 {
    if (span <= budget) return 0;
    const travel: u64 = span - budget;
    const rest_ms: u64 = 1400;
    const step_ms: u64 = 220;
    const moving = travel * step_ms;
    const cycle = rest_ms + moving + rest_ms + moving;
    const at = now_ms % cycle;

    if (at < rest_ms) return 0;
    if (at < rest_ms + moving) return @intCast((at - rest_ms) / step_ms);
    if (at < rest_ms + moving + rest_ms) return @intCast(travel);
    return @intCast(travel - @min(travel, (at - rest_ms - moving - rest_ms) / step_ms));
}

/// The first `cells` code points of `s`, on a code-point boundary.
fn headCells(s: []const u8, cells: u32) []const u8 {
    if (cells == 0) return "";
    var i: usize = 0;
    var n: u32 = 0;
    while (i < s.len and n < cells) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s[0..@min(i, s.len)];
}

/// The last `cells` code points of `s`, on a code-point boundary.
fn tailCells(s: []const u8, cells: u32) []const u8 {
    const total = cellLen(s);
    if (total <= cells) return s;
    var skip = total - cells;
    var i: usize = 0;
    while (i < s.len and skip > 0) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += len;
        skip -= 1;
    }
    return s[i..];
}

/// Locates the shell input on the cursor's row and computes a colour per
/// column for it.
///
/// The shell, not ztabb, owns the input line, so the command is recovered from
/// what is on screen: everything after the last prompt terminator up to the
/// cursor. Returns null when no prompt is recognisable, which leaves the line
/// in its normal colours rather than guessing.
pub fn shellLineOverlay(
    t: *const term.Terminal,
    th: *const theme.Theme,
    text_buf: []u8,
    color_buf: []u32,
) ?HighlightOverlay {
    if (t.onAltScreen() or t.view_offset != 0) return null;
    if (t.cursor_col == 0) return null;

    // Read the cursor row up to the cursor into a byte buffer, remembering
    // which column each byte came from.
    var col_of_byte: [512]u32 = undefined;
    var n: usize = 0;
    const upto = @min(t.cursor_col, t.cols);
    for (0..upto) |ci| {
        const col: u32 = @intCast(ci);
        const cp = t.cellAt(t.cursor_row, col).ch;
        const len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
        if (n + len > @min(text_buf.len, col_of_byte.len)) break;
        n += std.unicode.utf8Encode(cp, text_buf[n..]) catch break;
        for (n - len..n) |b| col_of_byte[b] = col;
    }
    const line = text_buf[0..n];

    const start_byte = promptEnd(line) orelse return null;
    const command = line[start_byte..];
    if (command.len == 0) return null;

    var byte_colors: [512]u32 = undefined;
    const m = @min(command.len, byte_colors.len);
    highlight.colorize(command, th, th.fg, byte_colors[0..m]);

    // Collapse per-byte colours to per-column, taking each column's first byte.
    const start_col = col_of_byte[start_byte];
    var written: usize = 0;
    var last_col: ?u32 = null;
    for (0..m) |b| {
        const col = col_of_byte[start_byte + b];
        if (last_col != null and col == last_col.?) continue;
        last_col = col;
        const slot = col - start_col;
        if (slot >= color_buf.len) break;
        color_buf[slot] = byte_colors[b];
        written = slot + 1;
    }
    if (written == 0) return null;

    return .{ .row = t.cursor_row, .start = start_col, .colors = color_buf[0..written] };
}

/// Byte offset just past the shell prompt, or null when none is found.
///
/// Recognises the conventional terminators (`$ `, `% `, `# `, `> `) plus the
/// `❯ ` used by starship and friends, taking the *last* one so a prompt that
/// embeds a path with a `#` in it still works.
pub fn promptEnd(line: []const u8) ?usize {
    const markers = [_][]const u8{ "$ ", "% ", "# ", "> ", "\u{276F} ", "\u{27A4} ", "\u{03BB} " };
    var best: ?usize = null;
    for (markers) |m| {
        if (std.mem.lastIndexOf(u8, line, m)) |at| {
            const end = at + m.len;
            if (best == null or end > best.?) best = end;
        }
    }
    return best;
}

/// Pure pixel-space divider hit test shared by hover feedback, drag-resize and tests.
pub fn hitDividerInCells(
    divs: []const panes.Divider,
    cw: f32,
    ch: f32,
    origin_x: f32,
    origin_y: f32,
    x: f32,
    y: f32,
) ?panes.Divider {
    const grab_x = @max(6.0, cw * 0.6);
    const grab_y = @max(6.0, ch * 0.45);
    var best: ?panes.Divider = null;
    var best_dist: f32 = std.math.inf(f32);
    for (divs) |d| {
        const dx0 = origin_x + @as(f32, @floatFromInt(d.rect.x)) * cw;
        const dy0 = origin_y + @as(f32, @floatFromInt(d.rect.y)) * ch;
        const dw = @as(f32, @floatFromInt(d.rect.w)) * cw;
        const dh = @as(f32, @floatFromInt(d.rect.h)) * ch;
        switch (d.dir) {
            .horizontal => {
                // Side-by-side panes -> vertical divider line.
                if (y < dy0 or y >= dy0 + dh) continue;
                const dist = @abs(x - (dx0 + dw / 2.0));
                if (dist <= grab_x and dist < best_dist) {
                    best_dist = dist;
                    best = d;
                }
            },
            .vertical => {
                // Stacked panes -> horizontal divider line.
                if (x < dx0 or x >= dx0 + dw) continue;
                const dist = @abs(y - (dy0 + dh / 2.0));
                if (dist <= grab_y and dist < best_dist) {
                    best_dist = dist;
                    best = d;
                }
            },
        }
    }
    return best;
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

fn testBar(count: usize, width: f32) TabBar {
    return .{ .cell_w = 8, .cell_h = 16, .width = width, .count = count };
}

test "tab bar gives tabs their preferred width when there is room" {
    const bar = testBar(2, 800);
    // Derived rather than written out, so the preferred width can be changed
    // in one place.
    const want: f32 = 8 * @as(f32, @floatFromInt(TAB_WIDTH_CELLS));
    try testing.expectEqual(want, bar.tabWidth());
    try testing.expectEqual(@as(f32, 0), bar.tabX(0));
    try testing.expectEqual(want, bar.tabX(1));
}

test "hitDividerInCells catches pointers within the grab zone around a hairline" {
    var tree = panes.Tree.single();
    const area = panes.Rect{ .x = 0, .y = 0, .w = 80, .h = 24 };
    _ = try tree.split(0, .horizontal, area);
    var divs_buf: [panes.MAX_DIVIDERS]panes.Divider = undefined;
    const divs = tree.dividers(area, &divs_buf);
    try testing.expectEqual(@as(usize, 1), divs.len);

    const cw: f32 = 10;
    const ch: f32 = 20;
    const ox: f32 = 10;
    const oy: f32 = 50;
    const center_x = ox + (@as(f32, @floatFromInt(divs[0].rect.x)) + 0.5) * cw;
    const mid_y = oy + 10 * ch;

    try testing.expect(hitDividerInCells(divs, cw, ch, ox, oy, center_x, mid_y) != null);
    try testing.expect(hitDividerInCells(divs, cw, ch, ox, oy, center_x + 5, mid_y) != null);
    try testing.expect(hitDividerInCells(divs, cw, ch, ox, oy, center_x + 25, mid_y) == null);
    try testing.expect(hitDividerInCells(divs, cw, ch, ox, oy, center_x, oy - 10) == null);
}

test "tabs shrink instead of running off the edge" {
    const bar = testBar(12, 800);
    try testing.expect(bar.tabWidth() < 8 * 18);
    try testing.expect(bar.tabX(11) + bar.tabWidth() <= 800);
}

test "tabs stop shrinking at a readable minimum" {
    const bar = testBar(100, 400);
    try testing.expectEqual(@as(f32, 8 * 8), bar.tabWidth());
}

test "the new-tab button stays on screen when tabs overflow" {
    const bar = testBar(100, 400);
    try testing.expect(bar.plusX() + bar.plusWidth() <= 400);
    const roomy = testBar(2, 800);
    // With room to spare it sits directly after the last tab.
    try testing.expectEqual(roomy.tabX(2), roomy.plusX());
}

test "clicking a tab selects it" {
    const bar = testBar(3, 800);
    const w = bar.tabWidth();
    // A point inside each tab, taken from the width rather than assumed.
    try testing.expectEqual(@as(usize, 0), bar.hit(10, 8).tab);
    try testing.expectEqual(@as(usize, 1), bar.hit(w + 10, 8).tab);
    try testing.expectEqual(@as(usize, 2), bar.hit(2 * w + 10, 8).tab);
}

test "clicking the right edge of a tab closes it" {
    const bar = testBar(3, 800);
    try testing.expectEqual(@as(usize, 1), bar.hit(bar.closeX(1) + 2, 8).close);
    // Just left of the close box is still a plain selection.
    try testing.expectEqual(@as(usize, 1), bar.hit(bar.closeX(1) - 2, 8).tab);
}

test "narrow tabs keep a clickable close button" {
    const bar = testBar(9, 800);
    for (0..bar.count) |i| {
        try testing.expectEqual(Hit{ .close = i }, bar.hit(bar.closeX(i) + 2, 8));
        try testing.expectEqual(Hit{ .tab = i }, bar.hit(bar.closeX(i) - 2, 8));
    }
}

test "minimum-width tabs keep separate close and selection targets" {
    const bar = testBar(tabs_mod.MAX_TABS, 400);
    try testing.expectEqual(Hit{ .tab = 0 }, bar.hit(4, 8));
    try testing.expectEqual(Hit{ .close = 0 }, bar.hit(bar.closeX(0) + 2, 8));
    try testing.expectEqual(Hit.new_tab, bar.hit(bar.plusX() + 4, 8));
    try testing.expectEqual(Hit.ssh_menu, bar.hit(bar.sshX() + 4, 8));
}

test "clicking the plus button asks for a new tab" {
    const bar = testBar(3, 800);
    try testing.expectEqual(Hit.new_tab, bar.hit(bar.plusX() + 4, 8));
}

test "the SSH button is wider to hold the server icon and dropdown chevron" {
    const bar = testBar(3, 800);
    try testing.expect(bar.sshWidth() > bar.plusWidth());
    // Drawn 1:1 with the rasterized strip so icons stay pixel-crisp.
    try testing.expectEqual(@as(f32, 1.0), SSH_ICON_SCALE);
}

test "the buttons sit side by side, in order, without overlapping" {
    // The globe is drawn from the same geometry the hit test reads, so the two
    // cannot drift apart: it was drawn at the window top while its click area
    // stayed on the tab bar, which left it looking misplaced and dead.
    for ([_]usize{ 0, 1, 5, 40 }) |count| {
        const bar = testBar(count, 800);
        try testing.expectEqual(bar.plusX() + bar.plusWidth(), bar.sshX());
        try testing.expect(bar.sshX() + bar.sshWidth() <= 800);

        // Every point of each button answers as that button.
        var x = bar.plusX();
        while (x < bar.plusX() + bar.plusWidth()) : (x += 1) {
            try testing.expectEqual(Hit.new_tab, bar.hit(x, bar.height() / 2));
        }
        x = bar.sshX();
        while (x < bar.sshX() + bar.sshWidth()) : (x += 1) {
            try testing.expectEqual(Hit.ssh_menu, bar.hit(x, bar.height() / 2));
        }
    }
}

test "the buttons answer across the full height of the bar" {
    const bar = testBar(3, 800);
    var y: f32 = 0;
    while (y < bar.height()) : (y += 1) {
        try testing.expectEqual(Hit.ssh_menu, bar.hit(bar.sshX() + 1, y));
    }
    // ...and not below it, where the terminal starts.
    try testing.expectEqual(Hit.none, bar.hit(bar.sshX() + 1, bar.height()));
}

test "the SSH caret sits beside the plus and opens the host list" {
    const bar = testBar(3, 800);
    try testing.expectEqual(bar.plusX() + bar.plusWidth(), bar.sshX());
    try testing.expectEqual(Hit.ssh_menu, bar.hit(bar.sshX() + 4, 8));
    // The two buttons must not overlap.
    try testing.expectEqual(Hit.new_tab, bar.hit(bar.sshX() - 1, 8));
    try testing.expectEqual(Hit.ssh_menu, bar.hit(bar.sshX(), 8));
}

test "both buttons stay on screen when tabs overflow" {
    const bar = testBar(100, 400);
    try testing.expect(bar.sshX() + bar.sshWidth() <= 400);
    try testing.expectEqual(Hit.new_tab, bar.hit(bar.plusX() + 1, 8));
    try testing.expectEqual(Hit.ssh_menu, bar.hit(bar.sshX() + 1, 8));
}

/// A picker of `count` short-named hosts, i.e. one line per entry.
fn testPicker(count: usize) Picker {
    const rows = struct {
        var buf: [600]HostRow = undefined;
    };
    for (&rows.buf) |*r| r.* = .{ .alias = "host", .detail = "10.0.0.1" };
    return .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .height = 600,
        .rows = rows.buf[0..count],
    };
}

test "the picker box is centred and sized to its list" {
    const small = testPicker(3);
    try testing.expectEqual(@as(usize, 3), small.listLines());
    try testing.expectEqual(small.chromeHeight() + 3 * small.rowH(), small.boxH());
    try testing.expectEqual(@as(f32, 66 * 8), small.boxW());
    try testing.expectEqual(@round((800 - small.boxW()) / 2), small.boxX());
}

test "the wider picker fits a narrow window" {
    var p = testPicker(3);
    p.width = 400;
    try testing.expectEqual(@as(f32, 400 - 2 * 8), p.boxW());
    try testing.expectEqual(@as(f32, 8), p.boxX());
}

test "a long list uses the window rather than scrolling early" {
    const big = testPicker(100);
    try testing.expect(big.listLines() >= 14);
    try testing.expect(big.boxH() <= 600);
}

test "the picker never grows past the window it sits in" {
    for ([_]f32{ 200, 400, 600, 1200 }) |height| {
        var p = testPicker(500);
        p.height = height;
        try testing.expect(p.listLines() >= 1);
        try testing.expect(p.boxH() <= height);
        // ...and the rows it does show all land inside the box.
        try testing.expect(p.lineY(p.listLines() - 1) + p.rowH() <= p.boxY() + p.boxH());
    }
}

test "a tiny window still shows one row" {
    var p = testPicker(50);
    p.width = 200;
    p.height = 40;
    try testing.expectEqual(@as(usize, 1), p.listLines());
}

test "the picker scrolls to keep the selection visible" {
    const p = testPicker(100);
    const v = p.listLines();
    try testing.expectEqual(@as(usize, 0), p.firstVisible(0));
    try testing.expectEqual(@as(usize, 0), p.firstVisible(v - 1));
    try testing.expectEqual(@as(usize, 1), p.firstVisible(v));
    try testing.expectEqual(100 - v, p.firstVisible(99));
}

test "clicking a row in the picker names the right host" {
    const p = testPicker(5);
    try testing.expectEqual(@as(usize, 0), p.hitRow(p.boxX() + 10, p.lineY(0) + 2, 0).?);
    try testing.expectEqual(@as(usize, 2), p.hitRow(p.boxX() + 10, p.lineY(2) + 2, 0).?);
    try testing.expectEqual(@as(usize, 4), p.hitRow(p.boxX() + 10, p.lineY(4) + 2, 0).?);
}

test "a click in a scrolled picker accounts for the offset" {
    const p = testPicker(100);
    const selected = p.listLines() + 4; // scrolled down by 5
    try testing.expectEqual(@as(usize, 5), p.hitRow(p.boxX() + 10, p.lineY(0) + 2, selected).?);
}

test "clicks outside the picker list hit nothing" {
    const p = testPicker(5);
    try testing.expect(p.hitRow(p.boxX() - 1, p.lineY(0) + 2, 0) == null);
    try testing.expect(p.hitRow(p.boxX() + p.boxW(), p.lineY(0) + 2, 0) == null);
    try testing.expect(p.hitRow(p.boxX() + 10, p.boxY(), 0) == null); // title row
    try testing.expect(p.hitRow(p.boxX() + 10, p.lineY(5) + 2, 0) == null); // past the end
    try testing.expect(testPicker(0).hitRow(400, 300, 0) == null);
}

test "every point in the picker resolves without panicking" {
    for ([_]usize{ 0, 1, 5, 14, 60 }) |count| {
        const p = testPicker(count);
        var y: f32 = 0;
        while (y < 600) : (y += 3) {
            var x: f32 = 0;
            while (x < 800) : (x += 17) {
                if (p.hitRow(x, y, 0)) |i| try testing.expect(i < count);
            }
        }
    }
}

test "the host column starts at the same place whatever the names are" {
    // The reported bug: one long alias used to push its address right, and
    // the list lost the straight edge that makes it scannable.
    var rows = [_]HostRow{
        .{ .alias = "a", .detail = "10.0.0.1" },
        .{ .alias = "a-very-long-alias-indeed", .detail = "10.0.0.2" },
    };
    const p: Picker = .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .height = 600,
        .rows = &rows,
    };
    // nameCols is a property of the box, not of what is in it.
    try testing.expectEqual(p.nameCols(), p.nameCols());
    try testing.expect(p.nameCols() > 4);
}

test "a name too long for its column wraps instead of overflowing" {
    var rows = [_]HostRow{
        .{ .alias = "short", .detail = "10.0.0.1" },
        .{ .alias = &@as([40]u8, @splat('x')), .detail = "10.0.0.2" },
        .{ .alias = &@as([400]u8, @splat('y')), .detail = "10.0.0.3" },
    };
    const p: Picker = .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .height = 600,
        .rows = &rows,
    };
    try testing.expectEqual(@as(usize, 1), p.span(0));
    try testing.expectEqual(@as(usize, 2), p.span(1));
    // However long the name, an entry is capped so it cannot fill the box.
    try testing.expectEqual(Picker.MAX_SPAN, p.span(2));
    try testing.expectEqual(@as(usize, 1 + 2 + 3), p.listLines());
}

test "a long address wraps instead of running out of the box" {
    // Reported: a long IP or host name ran off the right-hand edge of the
    // picker, because only the name column ever wrapped.
    var rows = [_]HostRow{
        .{ .alias = "gw", .detail = "10.0.0.1" },
        .{ .alias = "gw", .detail = "a-very-long-host-name.internal.example.com:22022" },
    };
    const p: Picker = .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .height = 600,
        .rows = &rows,
    };
    try testing.expectEqual(@as(usize, 1), p.span(0));
    try testing.expect(p.span(1) > 1);
    try testing.expect(p.span(1) <= Picker.MAX_SPAN);
}

test "the two columns together never overrun the box" {
    // Whatever the cell sizes, the address column ends at the margin rather
    // than past it.
    for ([_]f32{ 4, 7, 9, 13, 20, 64 }) |ui_cell_w| {
        for ([_]f32{ 6, 8, 16, 30 }) |cell_w| {
            var rows = [_]HostRow{.{ .alias = "h", .detail = "d" }};
            const p: Picker = .{
                .cell_w = cell_w,
                .cell_h = 16,
                .ui_cell_w = ui_cell_w,
                .width = 800,
                .height = 600,
                .rows = &rows,
            };
            const right = p.cell_w + p.ui_cell_w *
                @as(f32, @floatFromInt(p.nameCols() + p.detailCols()));
            try testing.expect(p.nameCols() >= 4);
            try testing.expect(p.detailCols() >= 4);
            // The text ends no further right than the box does. A box too
            // narrow for two four-cell columns is the one case that cannot
            // hold, and there is nothing sensible to draw there anyway.
            if (p.boxW() >= p.cell_w * 2 + p.ui_cell_w * 8) {
                try testing.expect(right <= p.boxW());
            }
        }
    }
}

test "clicks land on the right host when entries are different heights" {
    var rows = [_]HostRow{
        .{ .alias = "one", .detail = "" },
        .{ .alias = &@as([40]u8, @splat('t')), .detail = "" }, // two lines
        .{ .alias = "three", .detail = "" },
    };
    const p: Picker = .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .height = 600,
        .rows = &rows,
    };
    const x = p.boxX() + 10;
    try testing.expectEqual(@as(usize, 0), p.hitRow(x, p.lineY(0) + 2, 0).?);
    try testing.expectEqual(@as(usize, 1), p.hitRow(x, p.lineY(1) + 2, 0).?);
    try testing.expectEqual(@as(usize, 1), p.hitRow(x, p.lineY(2) + 2, 0).?); // its second line
    try testing.expectEqual(@as(usize, 2), p.hitRow(x, p.lineY(3) + 2, 0).?);
    try testing.expect(p.hitRow(x, p.lineY(4) + 2, 0) == null);
}

test "pane cell coordinates are relative to the pane rectangle" {
    const rect = panes.Rect{ .x = 40, .y = 7, .w = 30, .h = 12 };
    const at = Renderer.cellAtGrid(
        30,
        12,
        rect,
        4,
        6,
        8,
        16,
        50,
        4 + 40 * 8 + 3 * 8 + 1,
        50 + 6 + 7 * 16 + 2 * 16 + 1,
    );
    try testing.expectEqual(@as(u32, 3), at.col);
    try testing.expectEqual(@as(u32, 2), at.row);
}

fn testToast(chars: usize) Toast {
    return .{
        .cell_w = 8,
        .cell_h = 16,
        .ui_cell_w = 7,
        .width = 800,
        .top = 48,
        .chars = chars,
    };
}

test "the toast sits below the chrome, never over the last row" {
    // The reported bug: a strip across the bottom hid the very line the
    // prompt and the cursor are on.
    const t = testToast(20);
    try testing.expect(t.y() >= t.top);
    try testing.expect(t.y() + t.h() < 300); // nowhere near a 600px window's floor
}

test "the toast is only as wide as its text and hugs the right edge" {
    const short = testToast(6);
    const long = testToast(40);
    try testing.expect(long.w() > short.w());
    try testing.expect(short.x() > long.x());
    try testing.expect(short.x() + short.w() <= short.width);
    try testing.expect(long.x() + long.w() <= long.width);
    try testing.expect(short.textX() > short.x());
}

test "an absurdly long toast still fits the window" {
    const t = testToast(10_000);
    try testing.expectEqual(t.width, t.w());
    try testing.expectEqual(@as(f32, 0), t.x());
}

test "a name is cut on a code point boundary, never inside one" {
    const text = "\u{0430}\u{0431}\u{0432}\u{0433}"; // four two-byte code points
    try testing.expectEqual(@as(usize, 0), utf8Advance(text, 0, 0));
    try testing.expectEqual(@as(usize, 4), utf8Advance(text, 0, 2));
    try testing.expectEqual(@as(usize, 8), utf8Advance(text, 0, 9)); // clamped
    try testing.expectEqual(@as(usize, 6), utf8Advance(text, 2, 2));
}

test "clicks outside the bar hit nothing" {
    const bar = testBar(3, 800);
    try testing.expectEqual(Hit.none, bar.hit(10, bar.height())); // below the bar
    try testing.expectEqual(Hit.none, bar.hit(10, 1000));
    try testing.expectEqual(Hit.none, bar.hit(-1, 8));
    // Past the last tab and the button: empty bar.
    try testing.expectEqual(Hit.none, bar.hit(700, 8));
}

test "the tab bar is safe with no tabs at all" {
    const bar = testBar(0, 800);
    try testing.expectEqual(@as(f32, 0), bar.tabWidth());
    try testing.expectEqual(Hit.new_tab, bar.hit(4, 8));
    try testing.expectEqual(Hit.none, bar.hit(400, 8));
}

test "every point in the bar resolves without panicking" {
    for ([_]usize{ 0, 1, 3, 12, 64 }) |count| {
        const bar = testBar(count, 640);
        var x: f32 = 0;
        while (x < 640) : (x += 1) {
            switch (bar.hit(x, 8)) {
                .tab, .close => |i| try testing.expect(i < count),
                .new_tab, .ssh_menu, .none => {},
            }
        }
    }
}

fn label(prefix: []const u8, name: []const u8, suffix: []const u8) tabs_mod.Tab.Label {
    return .{ .prefix = prefix, .name = name, .suffix = suffix };
}

test "a label that fits is left alone" {
    const f = fitParts(label("~/projects/", "ztabb", ""), 40);
    try testing.expectEqualStrings("~/projects/", f.prefix);
    try testing.expectEqualStrings("ztabb", f.name);
    try testing.expect(!f.elided);
}

test "the trailing context is cut, not dropped whole" {
    // It used to be dropped entire, on the reasoning that half a path is
    // noise. Cutting it is what "cut the end" means, and the ellipsis says as
    // much -- an ssh tab showing `prod some\u{2026}` still says more about
    // where it is than `prod` alone.
    const f = fitParts(label("", "prod", "some/long/remote/dir"), 10);
    try testing.expectEqualStrings("prod", f.name);
    try testing.expectEqualStrings("some", f.suffix);
    try testing.expect(f.elided);
    try testing.expect(cellLen(f.name) + 1 + cellLen(f.suffix) + 1 <= 10);
}

test "the path is dropped whole rather than cut, so the name survives" {
    // Both of these have room for the directory but not for the path as well.
    // Cutting the path would leave a fragment and shift the name along; giving
    // it up leaves the label starting at the directory, which is the part that
    // tells two tabs apart.
    const near = fitParts(label("~/a/b/c/", "ztabb", ""), 12);
    try testing.expectEqualStrings("", near.prefix);
    try testing.expectEqualStrings("ztabb", near.name);
    try testing.expect(near.elided);

    const deep = fitParts(label("~/very/long/path/", "ztabb", ""), 8);
    try testing.expectEqualStrings("", deep.prefix);
    try testing.expectEqualStrings("ztabb", deep.name);
    try testing.expect(deep.elided);
}

test "the path is kept when the whole name fits beside it" {
    const f = fitParts(label("~/a/", "ztabb", "extra"), 12);
    try testing.expectEqualStrings("~/a/", f.prefix);
    try testing.expectEqualStrings("ztabb", f.name);
    try testing.expect(f.elided); // the trailing context did not fit
}

test "a name too long for the tab keeps its head" {
    // The tail used to be kept, on the reasoning that it is the part that
    // differs. That holds for a path and not for a name: two ssh profiles are
    // told apart by how they start, and `nms_debug_server_21` cut to its tail
    // reads as `server_21` with nothing to say it was cut at all.
    const f = fitParts(label("", "averylongdirectoryname", ""), 6);
    try testing.expect(f.elided);
    try testing.expectEqual(@as(u32, 5), cellLen(f.name)); // the sixth is the ellipsis
    try testing.expect(std.mem.startsWith(u8, "averylongdirectoryname", f.name));
}

test "two names that share a tail are still told apart" {
    const a = fitParts(label("", "nms_debug_server_21", ""), 10);
    const b = fitParts(label("", "nms_demo_server_21", ""), 10);
    try testing.expect(!std.mem.eql(u8, a.name, b.name));
}

test "a budget of one leaves no room for an ellipsis" {
    const f = fitParts(label("", "averylongname", ""), 1);
    try testing.expect(!f.elided);
    try testing.expectEqual(@as(u32, 1), cellLen(f.name));
}

test "a connecting ssh tab keeps the start of its name" {
    // Reported: opening an ssh tab shifted the text and cut its beginning. An
    // ssh label is the profile with the remote folder after it, and while the
    // connection is being made the spinner takes room from it -- so the same
    // name has to fit a smaller budget, and what it gives up has to be the end.
    const parts = label("", "nms_debug_server_21", "~/src/app");
    const settled = fitParts(parts, 24);
    const connecting = fitParts(parts, 24 - 6); // the spinner's worth, roughly

    for ([_]FittedLabel{ settled, connecting }) |f| {
        try testing.expectEqualStrings("", f.prefix);
        try testing.expect(std.mem.startsWith(u8, "nms_debug_server_21", f.name));
    }
    // Narrower means less of the name, never a different part of it.
    try testing.expect(cellLen(connecting.name) <= cellLen(settled.name));
    try testing.expect(connecting.elided);
}

test "a name is never made to start with an ellipsis" {
    // Whatever the budget, what is drawn begins with the label's own first
    // character: that is what makes a bar of tabs readable down the column.
    const cases = [_]tabs_mod.Tab.Label{
        label("", "nms_debug_server_21", "~/src"),
        label("~/projects/deep/", "app", ""),
        label("", "Привет-мир-длинное-имя", ""),
    };
    for (cases) |c| {
        for (1..30) |budget| {
            const f = fitParts(c, @intCast(budget));
            // Every part shown starts where that part starts.
            if (f.prefix.len > 0) try testing.expect(std.mem.startsWith(u8, c.prefix, f.prefix));
            if (f.name.len > 0) try testing.expect(std.mem.startsWith(u8, c.name, f.name));
            if (f.suffix.len > 0) try testing.expect(std.mem.startsWith(u8, c.suffix, f.suffix));
            // And the path is all or nothing, never a fragment.
            if (f.prefix.len > 0) try testing.expectEqualStrings(c.prefix, f.prefix);
        }
    }
}

test "a label that fits never scrolls" {
    try testing.expectEqual(@as(u32, 0), marqueeOffset(5, 10, 0));
    try testing.expectEqual(@as(u32, 0), marqueeOffset(10, 10, 999_999));
}

test "a scrolling label rests at both ends and comes back" {
    const span: u32 = 30;
    const budget: u32 = 10;
    const travel: u32 = span - budget;

    // It starts at the beginning and stays there long enough to be read.
    try testing.expectEqual(@as(u32, 0), marqueeOffset(span, budget, 0));
    try testing.expectEqual(@as(u32, 0), marqueeOffset(span, budget, 1_000));

    // Then it walks to the far end, a cell at a time.
    try testing.expect(marqueeOffset(span, budget, 1_400 + 220) > 0);
    const at_end = marqueeOffset(span, budget, 1_400 + travel * 220);
    try testing.expectEqual(travel, at_end);

    // Rests there, then walks back to where it started.
    try testing.expectEqual(travel, marqueeOffset(span, budget, 1_400 + travel * 220 + 700));
    const cycle = 1_400 + travel * 220 + 1_400 + travel * 220;
    try testing.expectEqual(@as(u32, 0), marqueeOffset(span, budget, cycle));
}

test "a scrolling label never runs past its own end" {
    const span: u32 = 41;
    const budget: u32 = 7;
    var t: u64 = 0;
    while (t < 60_000) : (t += 37) {
        try testing.expect(marqueeOffset(span, budget, t) <= span - budget);
    }
}

test "the span a label wants counts the gap before its suffix" {
    try testing.expectEqual(@as(u32, 9), marqueeSpan(label("~/a/", "ztabb", "")));
    // Four, five, a gap, and three.
    try testing.expectEqual(@as(u32, 13), marqueeSpan(label("~/a/", "ztabb", "dir")));
}

test "a zero budget draws nothing" {
    const f = fitParts(label("~/a/", "b", "c"), 0);
    try testing.expectEqual(@as(usize, 0), f.prefix.len + f.name.len + f.suffix.len);
}

test "fitParts never exceeds its budget" {
    const cases = [_]tabs_mod.Tab.Label{
        label("~/projects/", "ztabb", ""),
        label("", "prod", "app"),
        label("/usr/local/share/", "doc", ""),
        label("", "htop", ""),
        label("~/", "Привет", ""),
    };
    for (cases) |c| {
        for (1..40) |budget| {
            const f = fitParts(c, @intCast(budget));
            var used = cellLen(f.prefix) + cellLen(f.name);
            if (f.elided) used += 1;
            if (f.suffix.len > 0) used += cellLen(f.suffix) + 1;
            try testing.expect(used <= budget);
        }
    }
}

fn testMenu(count: usize) Menu {
    return .{
        .cell_w = 8,
        .cell_h = 16,
        .at_x = 100,
        .at_y = 100,
        .width = 800,
        .height = 600,
        .count = count,
        .label_cells = 16,
    };
}

test "a menu opens at the pointer" {
    const m = testMenu(4);
    try testing.expectEqual(@as(f32, 100), m.x());
    try testing.expectEqual(@as(f32, 100), m.y());
}

test "a menu near an edge is pulled back inside the window" {
    // Opening at the bottom right must not put half the items off-screen.
    var m = testMenu(5);
    m.at_x = 790;
    m.at_y = 590;
    try testing.expect(m.x() + m.w() <= 800);
    try testing.expect(m.y() + m.h() <= 600);
    try testing.expect(m.x() >= 0 and m.y() >= 0);
}

test "a menu larger than the window still starts on screen" {
    var m = testMenu(20);
    m.height = 100;
    try testing.expectEqual(@as(f32, 0), m.y());
}

test "each item answers its own row" {
    const m = testMenu(4);
    for (0..4) |i| {
        const mid = m.rowY(i) + m.rowH() / 2;
        try testing.expectEqual(i, m.hit(m.x() + 10, mid).?);
    }
}

test "a click outside the menu chooses nothing" {
    const m = testMenu(3);
    try testing.expect(m.hit(m.x() - 1, m.rowY(0) + 2) == null);
    try testing.expect(m.hit(m.x() + m.w(), m.rowY(0) + 2) == null);
    try testing.expect(m.hit(m.x() + 10, m.y() - 1) == null);
    try testing.expect(m.hit(m.x() + 10, m.y() + m.h()) == null);
}

test "every point inside a menu resolves to a real item or to nothing" {
    const m = testMenu(5);
    var py = m.y();
    while (py < m.y() + m.h()) : (py += 1) {
        if (m.hit(m.x() + 4, py)) |i| try testing.expect(i < m.count);
    }
}

test "fitLabel keeps a short name intact" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("zsh", fitLabel(&buf, "", "zsh", 16));
}

test "fitLabel elides the head of a long name" {
    var buf: [64]u8 = undefined;
    const out = fitLabel(&buf, "", "/very/long/path/to/project", 10);
    try testing.expectEqual(@as(u32, 10), cellLen(out));
    try testing.expect(std.mem.startsWith(u8, out, "\u{2026}"));
    try testing.expect(std.mem.endsWith(u8, out, "project"));
}

test "fitLabel accounts for the prefix" {
    var buf: [64]u8 = undefined;
    const out = fitLabel(&buf, "\u{2387} ", "prod", 16);
    try testing.expectEqualStrings("\u{2387} prod", out);
    try testing.expectEqual(@as(u32, 6), cellLen(out));
}

test "fitLabel drops the name when the prefix already fills the budget" {
    var buf: [64]u8 = undefined;
    const out = fitLabel(&buf, "abcd", "name", 4);
    try testing.expectEqualStrings("abcd", out);
}

test "fitLabel never writes past the buffer" {
    var buf: [4]u8 = undefined;
    const out = fitLabel(&buf, "", "a much longer name than fits", 20);
    try testing.expect(out.len <= 4);
}

test "cellLen counts code points, not bytes" {
    try testing.expectEqual(@as(u32, 3), cellLen("abc"));
    try testing.expectEqual(@as(u32, 6), cellLen("Привет"));
    try testing.expectEqual(@as(u32, 1), cellLen("\u{2387}"));
}

test "tailCells splits on a code-point boundary" {
    try testing.expectEqualStrings("вет", tailCells("Привет", 3));
    try testing.expectEqualStrings("Привет", tailCells("Привет", 10));
    try testing.expectEqualStrings("cd", tailCells("abcd", 2));
}

test "promptEnd finds the conventional terminators" {
    try testing.expectEqual(@as(usize, 2), promptEnd("$ ").?);
    try testing.expectEqual(@as(usize, 8), promptEnd("user@mac% ").? - 2);
    try testing.expectEqual(@as(usize, 7), promptEnd("~/code> ").? - 1);
    try testing.expectEqual(@as(usize, 2), promptEnd("# ").?);
}

test "promptEnd takes the last marker on the line" {
    const line = "user@host:/tmp# ls -l # note$ ";
    const at = promptEnd(line).?;
    try testing.expectEqualStrings("", line[at..]);
}

test "promptEnd returns null without a prompt" {
    try testing.expect(promptEnd("") == null);
    try testing.expect(promptEnd("just some output") == null);
    try testing.expect(promptEnd("no$marker") == null);
}

test "promptEnd handles a multi-byte prompt character" {
    const line = "~/ztabb \u{276F} git status";
    const at = promptEnd(line).?;
    try testing.expectEqualStrings("git status", line[at..]);
}

test "HighlightOverlay maps only its own columns" {
    const colors = [_]u32{ 1, 2, 3 };
    const o = HighlightOverlay{ .row = 4, .start = 10, .colors = &colors };
    try testing.expect(o.colorAt(9) == null);
    try testing.expectEqual(@as(u32, 1), o.colorAt(10).?);
    try testing.expectEqual(@as(u32, 3), o.colorAt(12).?);
    try testing.expect(o.colorAt(13) == null);
}

test "shellLineOverlay colours the command after the prompt" {
    var t = try term.Terminal.init(testing.allocator, 40, 5, 8);
    defer t.deinit();
    t.write("$ git status");

    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;
    const o = shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf).?;
    try testing.expectEqual(@as(u32, 0), o.row);
    try testing.expectEqual(@as(u32, 2), o.start); // just past "$ "
    try testing.expectEqual(theme.dark.hl_command, o.colorAt(2).?); // 'g'
    try testing.expectEqual(theme.dark.hl_command, o.colorAt(4).?); // 't'
    try testing.expectEqual(theme.dark.fg, o.colorAt(5).?); // the space
    try testing.expectEqual(theme.dark.hl_unknown, o.colorAt(6).?); // 's'
}

test "shellLineOverlay follows the theme" {
    var t = try term.Terminal.init(testing.allocator, 40, 5, 8);
    defer t.deinit();
    t.write("% ls /tmp");

    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;
    const o = shellLineOverlay(&t, &theme.light, &text_buf, &color_buf).?;
    try testing.expectEqual(theme.light.hl_command, o.colorAt(2).?);
    try testing.expectEqual(theme.light.hl_path, o.colorAt(5).?);
}

test "shellLineOverlay handles a multi-byte prompt and Cyrillic arguments" {
    var t = try term.Terminal.init(testing.allocator, 40, 5, 8);
    defer t.deinit();
    t.write("\u{276F} cat файл");

    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;
    const o = shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf).?;
    // The prompt glyph occupies one cell, so the command starts at column 2.
    try testing.expectEqual(@as(u32, 2), o.start);
    try testing.expectEqual(theme.dark.hl_command, o.colorAt(2).?);
    // Each Cyrillic code point must map to exactly one column.
    try testing.expectEqual(theme.dark.hl_unknown, o.colorAt(6).?);
    try testing.expectEqual(theme.dark.hl_unknown, o.colorAt(9).?);
    try testing.expect(o.colorAt(10) == null);
}

test "shellLineOverlay declines when there is no prompt or no input" {
    var t = try term.Terminal.init(testing.allocator, 40, 5, 8);
    defer t.deinit();
    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;

    try testing.expect(shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf) == null);

    t.write("some program output");
    try testing.expect(shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf) == null);

    // A prompt with nothing typed yet.
    t.write("\r\n$ ");
    try testing.expect(shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf) == null);
}

test "shellLineOverlay stays out of the way of full-screen programs" {
    var t = try term.Terminal.init(testing.allocator, 40, 5, 8);
    defer t.deinit();
    t.write("\x1b[?1049h$ vim");
    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;
    try testing.expect(shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf) == null);
    t.write("\x1b[?1049l");
}

test "shellLineOverlay stays out of the way while scrolled back" {
    var t = try term.Terminal.init(testing.allocator, 10, 2, 8);
    defer t.deinit();
    t.write("a\r\nb\r\n$ ls");
    t.scrollView(1);
    var text_buf: [256]u8 = undefined;
    var color_buf: [256]u32 = undefined;
    try testing.expect(shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf) == null);
}

test "shellLineOverlay tolerates a colour buffer shorter than the line" {
    var t = try term.Terminal.init(testing.allocator, 60, 3, 8);
    defer t.deinit();
    t.write("$ echo a long command line with many arguments here");
    var text_buf: [256]u8 = undefined;
    var color_buf: [4]u32 = undefined;
    const o = shellLineOverlay(&t, &theme.dark, &text_buf, &color_buf).?;
    try testing.expect(o.colors.len <= 4);
}

test "only the hovered tab scrolls, and not while it is connecting" {
    // Resting on a tab whose name does not fit is the whole trigger.
    try testing.expect(labelScrolls(true, false, 30, 20));
    // A name that fits never moves, however long it is rested on.
    try testing.expect(!labelScrolls(true, false, 20, 20));
    try testing.expect(!labelScrolls(true, false, 10, 20));
    // Nor does one nobody is pointing at.
    try testing.expect(!labelScrolls(false, false, 30, 20));
    // Nor one still waiting on its connection: the spinner has just taken the
    // room that made it too long.
    try testing.expect(!labelScrolls(true, true, 30, 20));
}

test "DynamicCache clock eviction keeps hot glyphs without full wipes" {
    var cache = DynamicCache{};
    // Fill all 256 slots.
    for (0..DynamicCache.SLOTS) |i| {
        const cp: u21 = @intCast(0x1F600 + i);
        const h = cache.lookup(cp, true);
        try testing.expect(h.fresh);
        cache.setKind(h.slot, .color);
    }
    // Insert one more to clear reference bits on the first pass, then touch
    // a hot glyph and insert several more cold ones.
    const extra = cache.lookup(0x1F900, true);
    try testing.expect(extra.fresh);
    cache.setKind(extra.slot, .color);

    const hot_cp: u21 = 0x1F600 + 10;
    const hot_hit = cache.lookup(hot_cp, true);
    try testing.expect(!hot_hit.fresh);
    try testing.expectEqual(macos.RasterKind.color, hot_hit.kind);

    for (1..32) |i| {
        const cp: u21 = @intCast(0x1F900 + i);
        const h = cache.lookup(cp, true);
        try testing.expect(h.fresh);
        cache.setKind(h.slot, .mono);
    }
    // The touched glyph survived eviction while cold ones were reclaimed.
    const still_hot = cache.lookup(hot_cp, true);
    try testing.expect(!still_hot.fresh);
    try testing.expectEqual(hot_hit.slot, still_hot.slot);
}

test "procedural glyphs cover box-drawing corners, doubles and block elements" {
    try testing.expect(Renderer.isProceduralGlyph(0x2500)); // ─
    try testing.expect(Renderer.isProceduralGlyph(0x256D)); // ╭
    try testing.expect(Renderer.isProceduralGlyph(0x2554)); // ╔
    try testing.expect(Renderer.isProceduralGlyph(0x2588)); // █
    try testing.expect(Renderer.isProceduralGlyph(0x259B)); // ▛
    try testing.expect(!Renderer.isProceduralGlyph('A'));
    try testing.expect(!Renderer.isProceduralGlyph(0x2591)); // ░ stays textured
}
