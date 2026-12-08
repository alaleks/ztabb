//! Screen model and VT/xterm escape-sequence parser.
//!
//! The parser is a state machine that survives buffer boundaries: a pty read
//! can split an escape sequence or a UTF-8 code point anywhere, so no decoding
//! state may live on the stack of `write`.
//!
//! Cells store *palette references* rather than resolved RGB, so switching the
//! theme recolours text that is already on screen.

const std = @import("std");
const theme = @import("theme");

/// How a cell's colour is chosen. Only 256-colour and truecolor escapes pin a
/// literal value; everything else defers to the active theme.
/// The tag is pinned to a byte and truecolor is stored as three bytes rather
/// than a `u24`: a `u24` payload forces the union to 4-byte alignment, which
/// costs it 8 bytes and every `Cell` 24 -- a size the scrollback then
/// multiplies by every row it keeps.
pub const Color = union(enum(u8)) {
    default,
    /// Index into the 256-colour cube; 0-15 come from the theme's ANSI palette.
    indexed: u8,
    rgb: [3]u8,

    pub fn fromRgb(v: u24) Color {
        return .{ .rgb = .{
            @truncate(v >> 16),
            @truncate(v >> 8),
            @truncate(v),
        } };
    }

    pub fn eql(a: Color, b: Color) bool {
        // Compare the tags explicitly: `b == .rgb` on a union with a pinned
        // tag type does not mean "b holds an rgb".
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .default => true,
            .indexed => |x| x == b.indexed,
            .rgb => |x| std.mem.eql(u8, &x, &b.rgb),
        };
    }
};

pub const Attrs = packed struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    inverse: bool = false,
    strike: bool = false,
    hidden: bool = false,
    /// Left half of a double-width character (emoji, CJK). The cell right
    /// beside it holds `ch == 0` as a continuation spacer.
    wide: bool = false,
};

pub const CursorStyle = enum(u8) {
    block,
    underline,
    bar,
};

pub const UnderlineStyle = enum(u3) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3,
    dotted = 4,
    dashed = 5,
};

/// Packs styled underline metadata into the free byte alongside `Attrs`,
/// keeping `Cell` at 16 bytes with zero heap allocations.
pub const ExtraAttrs = packed struct(u8) {
    underline_style: UnderlineStyle = .none,
    /// 0 means inherit foreground colour; 1..31 indexes `Terminal.ul_colors`.
    underline_color: u5 = 0,
};

pub const Cell = struct {
    ch: u21 = ' ',
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},
    extra: ExtraAttrs = .{},
    /// 0 means no hyperlink; non-zero indexes `Terminal`'s OSC 8 link pool.
    link_id: u16 = 0,

    pub const blank = Cell{};

    comptime {
        if (@sizeOf(Cell) != 16) @compileError("Cell must stay 16 bytes");
    }
};

/// Cursor position plus the attributes saved by DECSC / restored by DECRC.
const SavedCursor = struct {
    row: u32 = 0,
    col: u32 = 0,
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},
    extra: ExtraAttrs = .{},
    auto_wrap: bool = true,
};

const ParseState = enum {
    ground,
    esc,
    csi,
    osc,
    /// DCS/SOS/PM/APC: consumed and discarded up to the string terminator.
    dcs,
    /// Character-set designators such as `ESC ( B` — one byte to swallow.
    charset,
};

pub const MAX_PARAMS = 32;
pub const MAX_TITLE = 128;
pub const MAX_OSC = 512;
pub const MAX_CWD = 512;
pub const MAX_PROMPTS = 256;
pub const MAX_SEARCH_QUERY = 128;
pub const MAX_LINKS = 64;
pub const MAX_LINK_URL = 256;
/// Largest OSC 52 payload accepted, in base64 bytes: a few megabytes of text.
pub const MAX_CLIPBOARD = 8 << 20;

/// Fixed ring of OSC 8 hyperlink URLs, lazily allocated on first OSC 8 so
/// tabs without hyperlinks pay zero memory and tabs with them never reallocate.
pub const LinkPool = struct {
    urls: [MAX_LINKS][MAX_LINK_URL]u8 = undefined,
    lens: [MAX_LINKS]u16 = @splat(0),
    count: u16 = 0,
    next: u16 = 0,

    fn intern(self: *LinkPool, url: []const u8) u16 {
        if (url.len == 0 or url.len > MAX_LINK_URL) return 0;
        for (0..self.count) |i| {
            if (self.lens[i] == url.len and std.mem.eql(u8, self.urls[i][0..self.lens[i]], url)) {
                return @intCast(i + 1);
            }
        }
        const slot: u16 = if (self.count < MAX_LINKS) blk: {
            const s = self.count;
            self.count += 1;
            break :blk s;
        } else blk: {
            const s = self.next;
            self.next = @intCast((@as(usize, s) + 1) % MAX_LINKS);
            break :blk s;
        };
        @memcpy(self.urls[slot][0..url.len], url);
        self.lens[slot] = @intCast(url.len);
        return slot + 1;
    }

    fn get(self: *const LinkPool, id: u16) ?[]const u8 {
        if (id == 0 or id > self.count) return null;
        const slot = id - 1;
        return self.urls[slot][0..self.lens[slot]];
    }
};

pub const SearchMatch = struct {
    abs_row: u32,
    start_col: u32,
    end_col: u32, // exclusive
};

pub const SearchSummary = struct {
    total: u32 = 0,
    current_idx: u32 = 0,
    current: ?SearchMatch = null,
};

pub const Terminal = struct {
    gpa: std.mem.Allocator,

    cols: u32,
    rows: u32,
    cells: []Cell,
    /// One flag per screen row: the row ran to the right margin and continues
    /// on the next one. Re-wrapping on resize needs it to tell a wrapped
    /// continuation from a line of its own.
    wrapped: []bool,

    cursor_row: u32 = 0,
    cursor_col: u32 = 0,
    cursor_visible: bool = true,
    cursor_style: CursorStyle = .block,
    cursor_blink: bool = false,
    /// Set by the last printed glyph reaching the right margin; the wrap only
    /// happens when another glyph arrives (DEC "pending wrap").
    wrap_pending: bool = false,
    /// DECAWM (DECSET 7): wrap to the next row at the right margin. When off,
    /// characters written past the edge overwrite the last column instead.
    auto_wrap: bool = true,
    /// DECSET 2026 (Synchronized Output): true while a program is mid-frame
    /// redraw so the renderer can wait briefly instead of showing torn output.
    sync_output: bool = false,
    /// Last graphic character printed, for CSI `b` (REP) and U+FE0F promotion.
    last_ch: u21 = 0,
    /// True right after U+200D (ZWJ), so the joined emoji does not advance the
    /// cursor by another 2 columns and desync line wrapping.
    in_zwj: bool = false,

    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},
    extra: ExtraAttrs = .{},
    /// Small fixed palette for SGR 58 underline colours (1-indexed via `extra.underline_color`).
    ul_colors: [31]Color = @splat(.default),
    ul_color_len: u8 = 0,
    ul_color_next: u8 = 0,

    /// Inclusive scrolling region (DECSTBM).
    scroll_top: u32 = 0,
    scroll_bot: u32 = 0,

    saved: SavedCursor = .{},

    /// Alternate screen buffer (DECSET 1049), used by full-screen programs.
    alt: ?[]Cell = null,
    /// The primary screen's wrap flags while the alternate screen is up.
    alt_wrapped: []bool = &.{},
    alt_saved: SavedCursor = .{},

    /// Ring of scrolled-off rows. `sb_rows` are allocated and grow on demand up
    /// to `sb_cap`, so a tab that never scrolls pays nothing for its history.
    sb: []Cell = &.{},
    /// Wrap flags for the history ring, indexed by the same slots as `sb`.
    sb_wrapped: []bool = &.{},
    sb_cap: u32,
    sb_rows: u32 = 0,
    sb_head: u32 = 0,
    sb_len: u32 = 0,
    /// Rows the viewport is scrolled back from the live screen.
    view_offset: u32 = 0,
    /// Once the history passes this many bytes, the oldest half is dropped.
    memory_budget: usize = DEFAULT_MEMORY_BUDGET,
    /// How many times that has happened, so the caller can say so.
    compactions: u32 = 0,

    /// Window title from OSC 0/1/2, used as the tab label.
    title: [MAX_TITLE]u8 = @splat(0),
    title_len: usize = 0,
    /// Current working directory reported by the shell via OSC 7.
    cwd: [MAX_CWD]u8 = @splat(0),
    cwd_len: usize = 0,
    /// Total rows pushed to scrollback; gives every prompt a stable line id.
    total_scrolled: u64 = 0,
    /// Ring of monotonic line numbers marked by OSC 133;A (prompt start).
    prompt_rows: [MAX_PROMPTS]u64 = @splat(0),
    prompt_head: usize = 0,
    prompt_len: usize = 0,
    /// Set by OSC 133;D (command finished); cleared by the tab manager.
    command_done: bool = false,
    /// Active OSC 8 hyperlink id stamped onto newly printed cells (0 = none).
    active_link: u16 = 0,
    /// Lazily allocated OSC 8 URL ring buffer.
    links: ?*LinkPool = null,
    /// Kitty Keyboard Protocol progressive-enhancement flag stacks (primary + alt).
    kitty_stack: [8]u8 = @splat(0),
    kitty_len: u8 = 0,
    alt_kitty_stack: [8]u8 = @splat(0),
    alt_kitty_len: u8 = 0,

    /// True whenever the screen changed since the renderer last cleared it.
    dirty: bool = true,
    /// Set by BEL; the caller may flash the tab.
    bell: bool = false,
    /// DECSET 2004. When on, pasted text is wrapped in markers so the program
    /// can tell it from typing and refuse to run it.
    bracketed_paste: bool = false,
    /// What the program wants to hear about the mouse, and how.
    mouse: MouseMode = .{},

    state: ParseState = .ground,
    params: [MAX_PARAMS]u32 = @splat(0),
    /// Separator before each parameter (`:` for ITU T.416 subparameters, `;` or 0 otherwise).
    param_sep: [MAX_PARAMS]u8 = @splat(0),
    param_count: usize = 0,
    param_active: bool = false,
    /// CSI private marker such as `?` in `ESC [ ? 25 l`.
    csi_private: u8 = 0,
    /// CSI intermediate byte (0x20..0x2F), e.g. ` ` in `CSI 2 SP q`.
    csi_intermediate: u8 = 0,
    /// Pending terminal-to-host response bytes (e.g. CPR `\x1b[row;colR`).
    reply_buf: [64]u8 = @splat(0),
    reply_len: usize = 0,
    osc_buf: [MAX_OSC]u8 = @splat(0),
    osc_len: usize = 0,
    /// OSC 52 is the one string too long for `osc_buf`, so it grows here.
    osc52: bool = false,
    osc52_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Text a program copied with OSC 52, waiting for the caller to put it on
    /// the clipboard. This is how a program that owns the mouse -- Claude Code
    /// over ssh, vim, tmux -- copies its own selection.
    clipboard: ?[:0]u8 = null,
    /// Partially received UTF-8 sequence carried across `write` calls.
    utf8: [4]u8 = @splat(0),
    utf8_len: u3 = 0,
    utf8_need: u3 = 0,

    /// Which physical row the top of the screen is sitting at.
    ///
    /// The screen's rows are held in a ring. Scrolling the whole of it turns
    /// this index instead of moving every row, which is the difference between
    /// a scroll costing the size of the screen and costing one row -- and a
    /// line of output at the bottom of a full screen scrolls it every time.
    ///
    /// Nothing outside this file knows: `idx` and `wrapAt` do the turning, and
    /// every row is still reached by its logical number.
    row_base: u32 = 0,
    /// The ring the alternate screen was entered from, to turn back to.
    alt_base: u32 = 0,

    pub const DEFAULT_SCROLLBACK: u32 = 2000;
    /// Rows in the first scrollback allocation; it doubles from there.
    const SCROLLBACK_SEED: u32 = 128;
    /// Bytes a single tab's history may hold. The row cap alone does not
    /// bound it: a wide window makes every row expensive, so a tab tailing a
    /// log on a full-screen terminal could hold tens of megabytes.
    pub const DEFAULT_MEMORY_BUDGET: usize = 4 << 20;
    /// History never shrinks below this, however little the budget allows.
    const MIN_HISTORY_ROWS: u32 = 64;

    pub fn init(gpa: std.mem.Allocator, cols: u32, rows: u32, scrollback_rows: u32) !Terminal {
        const c = @max(cols, 1);
        const r = @max(rows, 1);

        const cells = try gpa.alloc(Cell, @as(usize, c) * r);
        errdefer gpa.free(cells);
        @memset(cells, Cell.blank);

        const wrapped = try gpa.alloc(bool, r);
        errdefer gpa.free(wrapped);
        @memset(wrapped, false);

        return .{
            .gpa = gpa,
            .cols = c,
            .rows = r,
            .cells = cells,
            .wrapped = wrapped,
            .scroll_bot = r - 1,
            .sb_cap = scrollback_rows,
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.osc52_buf.deinit(self.gpa);
        if (self.clipboard) |c| self.gpa.free(c);
        if (self.links) |lp| self.gpa.destroy(lp);
        if (self.alt) |a| self.gpa.free(a);
        self.gpa.free(self.alt_wrapped);
        self.gpa.free(self.sb_wrapped);
        self.gpa.free(self.sb);
        self.gpa.free(self.wrapped);
        self.gpa.free(self.cells);
        self.* = undefined;
    }

    // -- geometry ----------------------------------------------------------

    /// Where a logical row actually sits.
    fn physRow(self: *const Terminal, row: u32) u32 {
        return (row + self.row_base) % self.rows;
    }

    /// A logical row's continuation flag. `wrapped` is a row per entry, so it
    /// turns with the ring exactly as the cells do -- indexed straight, the
    /// two would disagree about which row is which.
    fn wrapAt(self: *const Terminal, row: u32) *bool {
        return &self.wrapped[self.physRow(row)];
    }

    fn idx(self: *const Terminal, row: u32, col: u32) usize {
        return @as(usize, self.physRow(row)) * self.cols + col;
    }

    pub fn cellAt(self: *const Terminal, row: u32, col: u32) Cell {
        if (row >= self.rows or col >= self.cols) return Cell.blank;
        return self.cells[self.idx(row, col)];
    }

    /// Resizes the grid.
    ///
    /// On the primary screen the content is re-wrapped: logical lines are
    /// rebuilt from the wrap flags and laid out again at the new width, so
    /// text does not stay boxed into the column count it was printed at. The
    /// alternate screen is only clipped -- the program that owns it redraws
    /// when it hears about the new size.
    pub fn resize(self: *Terminal, cols: u32, rows: u32) !void {
        const c = @max(cols, 1);
        const r = @max(rows, 1);
        if (c == self.cols and r == self.rows) return;

        if (self.alt == null) try self.reflow(c, r) else try self.clipResize(c, r);

        self.scroll_top = 0;
        self.scroll_bot = r - 1;
        self.wrap_pending = false;
        self.dirty = true;

        // Wider rows cost more, so a history that fitted before may not now.
        self.compactHistory();
    }

    /// Resize without re-wrapping: rows keep their columns, clipped or padded.
    fn clipResize(self: *Terminal, c: u32, r: u32) !void {
        // Every buffer is allocated before any of them is installed, so a
        // failure part-way through leaves the terminal exactly as it was
        // rather than with buffers of mismatched sizes.
        const new_cells = try self.gpa.alloc(Cell, @as(usize, c) * r);
        errdefer self.gpa.free(new_cells);
        @memset(new_cells, Cell.blank);

        const new_wrapped = try self.gpa.alloc(bool, r);
        errdefer self.gpa.free(new_wrapped);
        @memset(new_wrapped, false);

        const new_alt: ?[]Cell = if (self.alt != null) blk: {
            const a = try self.gpa.alloc(Cell, @as(usize, c) * r);
            @memset(a, Cell.blank);
            break :blk a;
        } else null;
        errdefer if (new_alt) |a| self.gpa.free(a);

        const new_alt_wrapped: []bool = if (self.alt != null)
            try self.gpa.alloc(bool, r)
        else
            &.{};
        errdefer self.gpa.free(new_alt_wrapped);
        @memset(new_alt_wrapped, false);

        // Stored rows are width-indexed. Rather than throwing the history
        // away on every resize -- which loses the scrollback the moment the
        // window is dragged -- re-lay it at the new width, clipping or padding
        // each row. Slots keep their positions, so the ring stays valid.
        const rewidth = c != self.cols and self.sb_rows > 0;
        const new_sb: ?[]Cell = if (rewidth) blk: {
            const sb = try self.gpa.alloc(Cell, @as(usize, self.sb_rows) * c);
            @memset(sb, Cell.blank);
            const keep = @min(self.cols, c);
            for (0..self.sb_rows) |row| {
                @memcpy(
                    sb[row * c ..][0..keep],
                    self.sb[row * self.cols ..][0..keep],
                );
            }
            break :blk sb;
        } else null;

        const copy_rows = @min(self.rows, r);
        const copy_cols = @min(self.cols, c);
        for (0..copy_rows) |row| {
            const src = self.cells[self.idx(@intCast(row), 0)..][0..copy_cols];
            @memcpy(new_cells[row * c ..][0..copy_cols], src);
            // If clipping split a wide character in half at the right edge, blank it.
            if (copy_cols > 0 and copy_cols < self.cols and new_cells[row * c + copy_cols - 1].attrs.wide) {
                new_cells[row * c + copy_cols - 1] = Cell.blank;
            }
            new_wrapped[row] = self.wrapAt(@intCast(row)).*;
        }

        if (new_alt) |a| {
            // Preserve the saved primary screen across resizes while inside
            // an alternate-screen app (e.g. agy, vim, htop).
            const old_alt = self.alt.?;
            for (0..copy_rows) |row| {
                const phys = (@as(u32, @intCast(row)) + self.alt_base) % self.rows;
                const src = old_alt[@as(usize, phys) * self.cols ..][0..copy_cols];
                @memcpy(a[row * c ..][0..copy_cols], src);
                if (copy_cols > 0 and copy_cols < self.cols and a[row * c + copy_cols - 1].attrs.wide) {
                    a[row * c + copy_cols - 1] = Cell.blank;
                }
                if (phys < self.alt_wrapped.len) new_alt_wrapped[row] = self.alt_wrapped[phys];
            }
            self.gpa.free(old_alt);
            self.alt = a;
            self.gpa.free(self.alt_wrapped);
            self.alt_wrapped = new_alt_wrapped;
        }
        if (new_sb) |sb| {
            self.gpa.free(self.sb);
            self.sb = sb;
        }

        self.gpa.free(self.cells);
        self.gpa.free(self.wrapped);
        self.cells = new_cells;
        self.wrapped = new_wrapped;
        // Rebuilt in order, so the ring starts again from the top.
        self.row_base = 0;
        // The buffer swapped out is rebuilt in order too -- blank, above --
        // so the turn recorded for it no longer describes anything. Left
        // behind, `leaveAltScreen` restores it over a screen that is no longer
        // turned that way, and one taken at a taller size is not even a row of
        // this one: the screen comes back rotated and every row written after
        // it lands in the wrong place.
        self.alt_base = 0;
        self.cols = c;
        self.rows = r;
        self.cursor_row = @min(self.cursor_row, r - 1);
        self.cursor_col = @min(self.cursor_col, c - 1);
    }

    // -- reflow ------------------------------------------------------------

    /// A cell carrying nothing: reflow trims these off the end of a logical
    /// line so the old width's padding does not become content at the new one.
    fn isPadding(cell: Cell) bool {
        return cell.ch == ' ' and
            Color.eql(cell.bg, .default) and
            @as(u8, @bitCast(cell.attrs)) == @as(u8, @bitCast(Attrs{}));
    }

    /// How many rows there are altogether: the history and then the screen.
    /// The space `srcRow` and a selection are counted in.
    pub fn absRows(self: *const Terminal) u32 {
        return self.sb_len + self.rows;
    }

    /// The absolute row a row of the viewport is showing.
    ///
    /// A selection is held in these rather than in viewport rows, so that
    /// scrolling moves the view over the selection rather than the selection
    /// over the text. Held the other way, dragging past the edge of the screen
    /// selected whatever happened to slide under the pointer.
    pub fn absRow(self: *const Terminal, view_row: u32) u32 {
        return self.sb_len - @min(self.view_offset, self.sb_len) + view_row;
    }

    /// Source row `i`: history first, oldest at 0, then the screen.
    pub fn srcRow(self: *const Terminal, i: u32) []const Cell {
        if (i < self.sb_len) return self.scrollbackRow(self.sb_len - i).?;
        return self.cells[self.idx(i - self.sb_len, 0)..][0..self.cols];
    }

    fn srcWrapped(self: *const Terminal, i: u32) bool {
        if (i < self.sb_len) {
            const slot = (self.sb_head + self.sb_rows - (self.sb_len - i)) % self.sb_rows;
            return self.sb_wrapped[slot];
        }
        return self.wrapAt(i - self.sb_len).*;
    }

    /// The logical line starting at source row `start`: how many rows it
    /// spans, and how many cells it holds once trailing padding is dropped.
    const Logical = struct { rows: u32, len: usize };

    fn logicalAt(self: *const Terminal, start: u32, total: u32) Logical {
        var n: u32 = 1;
        while (start + n < total and self.srcWrapped(start + n - 1)) n += 1;
        const last = self.srcRow(start + n - 1);
        var len: usize = last.len;
        while (len > 0 and isPadding(last[len - 1])) len -= 1;
        return .{ .rows = n, .len = @as(usize, n - 1) * self.cols + len };
    }

    /// Copies `dst.len` cells of the logical line at `start`, beginning at
    /// cell `from`.
    fn copyLogical(self: *const Terminal, start: u32, from: usize, dst: []Cell) void {
        for (dst, 0..) |*out, i| {
            const at = from + i;
            out.* = self.srcRow(start + @as(u32, @intCast(at / self.cols)))[at % self.cols];
        }
    }

    /// Rows one logical line occupies at width `c`, never fewer than one.
    fn outRows(line: Logical, c: u32) u32 {
        return @intCast(@max(1, (line.len + c - 1) / c));
    }

    /// Rebuilds history and screen at `c` x `r`, re-wrapping logical lines.
    ///
    /// Two passes: the first counts the rows the new width produces and finds
    /// where the cursor lands among them, the second writes only the rows that
    /// survive into freshly sized buffers. Counting first means no temporary
    /// copy of the whole history.
    fn reflow(self: *Terminal, c: u32, r: u32) !void {
        const total_src = self.sb_len + self.rows;
        const cursor_abs = self.sb_len + self.cursor_row;

        var total_out: u32 = 0;
        var cur_out_row: u32 = 0;
        var cur_out_col: u32 = 0;
        {
            var at: u32 = 0;
            while (at < total_src) {
                const line = self.logicalAt(at, total_src);
                var out = outRows(line, c);
                if (cursor_abs >= at and cursor_abs < at + line.rows) {
                    const off = @as(usize, cursor_abs - at) * self.cols + self.cursor_col;
                    const within: u32 = @intCast(off / c);
                    cur_out_row = total_out + within;
                    cur_out_col = @intCast(off % c);
                    // The cursor may sit past the end of what the line holds;
                    // its row still has to exist.
                    out = @max(out, within + 1);
                }
                total_out += out;
                at += line.rows;
            }
        }

        // The screen shows the last `r` rows, pulled up if that would leave
        // the cursor above them.
        var screen_start: u32 = if (total_out > r) total_out - r else 0;
        screen_start = @min(screen_start, cur_out_row);
        const hist_keep = @min(screen_start, self.maxHistoryRowsFor(c));
        const drop_before = screen_start - hist_keep;
        // Re-wrapping at a wider size can push the history past its budget;
        // dropping the oldest rows here is the same event `compactHistory`
        // reports, so it is counted the same way.
        if (hist_keep < screen_start) self.compactions += 1;

        const new_cells = try self.gpa.alloc(Cell, @as(usize, c) * r);
        errdefer self.gpa.free(new_cells);
        @memset(new_cells, Cell.blank);

        const new_wrapped = try self.gpa.alloc(bool, r);
        errdefer self.gpa.free(new_wrapped);
        @memset(new_wrapped, false);

        const new_sb: []Cell = if (hist_keep > 0)
            try self.gpa.alloc(Cell, @as(usize, hist_keep) * c)
        else
            &.{};
        errdefer self.gpa.free(new_sb);
        @memset(new_sb, Cell.blank);

        const new_sb_wrapped: []bool = if (hist_keep > 0)
            try self.gpa.alloc(bool, hist_keep)
        else
            &.{};
        errdefer self.gpa.free(new_sb_wrapped);
        @memset(new_sb_wrapped, false);

        const screen_end = screen_start + r;
        var out_at: u32 = 0;
        var at: u32 = 0;
        while (at < total_src and out_at < screen_end) {
            const line = self.logicalAt(at, total_src);
            var out = outRows(line, c);
            if (cursor_abs >= at and cursor_abs < at + line.rows) {
                const off = @as(usize, cursor_abs - at) * self.cols + self.cursor_col;
                out = @max(out, @as(u32, @intCast(off / c)) + 1);
            }
            var k: u32 = 0;
            while (k < out) : (k += 1) {
                const slot = out_at + k;
                if (slot < drop_before) continue;
                if (slot >= screen_end) break;
                const to_history = slot < screen_start;
                const dst = if (to_history)
                    new_sb[@as(usize, slot - drop_before) * c ..][0..c]
                else
                    new_cells[@as(usize, slot - screen_start) * c ..][0..c];
                const from = @as(usize, k) * c;
                const take = if (from < line.len) @min(@as(usize, c), line.len - from) else 0;
                self.copyLogical(at, from, dst[0..take]);
                @memset(dst[take..], Cell.blank);
                // Never leave half a double-width character stranded across a reflow seam.
                if (take > 0 and dst[0].ch == 0) dst[0] = Cell.blank;
                if (take == c and dst[c - 1].attrs.wide) dst[c - 1] = Cell.blank;
                if (to_history)
                    new_sb_wrapped[slot - drop_before] = k + 1 < out
                else
                    new_wrapped[slot - screen_start] = k + 1 < out;
            }
            out_at += out;
            at += line.rows;
        }

        self.gpa.free(self.cells);
        self.gpa.free(self.wrapped);
        self.gpa.free(self.sb);
        self.gpa.free(self.sb_wrapped);
        self.cells = new_cells;
        self.wrapped = new_wrapped;
        self.sb = new_sb;
        self.sb_wrapped = new_sb_wrapped;
        // Rebuilt in order, so the ring starts again from the top.
        self.row_base = 0;
        // Reflow only runs off the alternate screen, so there is no turn to
        // keep -- but the invariant that `alt_base` is a row of this screen
        // holds without having to know that.
        self.alt_base = 0;
        self.cols = c;
        self.rows = r;
        self.sb_rows = hist_keep;
        self.sb_len = hist_keep;
        self.sb_head = 0;
        self.view_offset = 0;
        self.cursor_row = @min(cur_out_row -| screen_start, r - 1);
        self.cursor_col = @min(cur_out_col, c - 1);
    }

    // -- scrollback --------------------------------------------------------

    /// Doubles the history ring, up to `sb_cap`. Rows are re-laid oldest-first
    /// so the ring stays in order across the move.
    fn growScrollback(self: *Terminal) void {
        const want = @min(
            if (self.sb_rows == 0) SCROLLBACK_SEED else self.sb_rows * 2,
            self.maxHistoryRows(),
        );
        if (want <= self.sb_rows) return;

        const new = self.gpa.alloc(Cell, @as(usize, want) * self.cols) catch return;
        const new_wrapped = self.gpa.alloc(bool, want) catch {
            self.gpa.free(new);
            return;
        };
        @memset(new, Cell.blank);
        @memset(new_wrapped, false);
        for (0..self.sb_len) |i| {
            const slot = (self.sb_head + self.sb_rows - self.sb_len + i) % self.sb_rows;
            @memcpy(
                new[i * self.cols ..][0..self.cols],
                self.sb[@as(usize, slot) * self.cols ..][0..self.cols],
            );
            new_wrapped[i] = self.sb_wrapped[slot];
        }
        self.gpa.free(self.sb);
        self.gpa.free(self.sb_wrapped);
        self.sb = new;
        self.sb_wrapped = new_wrapped;
        self.sb_rows = want;
        self.sb_head = self.sb_len;
    }

    /// Bytes the history currently occupies.
    pub fn historyBytes(self: *const Terminal) usize {
        return self.sb.len * @sizeOf(Cell);
    }

    /// Rows the history may hold: whichever of the row cap and the memory
    /// budget binds first.
    pub fn maxHistoryRows(self: *const Terminal) u32 {
        return self.maxHistoryRowsFor(self.cols);
    }

    /// The same, for a width the terminal has not taken on yet.
    fn maxHistoryRowsFor(self: *const Terminal, cols: u32) u32 {
        const row_bytes = @as(usize, cols) * @sizeOf(Cell);
        const by_budget = self.memory_budget / @max(row_bytes, 1);
        const capped = @min(by_budget, self.sb_cap);
        return @intCast(@max(capped, @min(MIN_HISTORY_ROWS, self.sb_cap)));
    }

    /// Shrinks the history back inside its budget, keeping the newest rows.
    ///
    /// Growing the window makes every stored row more expensive, so a history
    /// that fitted before a resize may not after. Dropping the oldest rows --
    /// the ones furthest from anything anyone scrolls back to -- returns that
    /// memory rather than holding it for the rest of the session.
    pub fn compactHistory(self: *Terminal) void {
        const target = self.maxHistoryRows();
        if (self.sb_rows <= target) return;

        const keep_rows = @max(target, 1);
        const new = self.gpa.alloc(Cell, @as(usize, keep_rows) * self.cols) catch return;
        const new_wrapped = self.gpa.alloc(bool, keep_rows) catch {
            self.gpa.free(new);
            return;
        };
        @memset(new, Cell.blank);
        @memset(new_wrapped, false);

        // Copy the newest `keep` rows, oldest first, so the ring stays ordered.
        const keep = @min(self.sb_len, keep_rows);
        for (0..keep) |i| {
            const back = keep - i; // rows back from the newest
            const slot = (self.sb_head + self.sb_rows - back) % self.sb_rows;
            @memcpy(
                new[i * self.cols ..][0..self.cols],
                self.sb[@as(usize, slot) * self.cols ..][0..self.cols],
            );
            new_wrapped[i] = self.sb_wrapped[slot];
        }

        self.gpa.free(self.sb);
        self.gpa.free(self.sb_wrapped);
        self.sb = new;
        self.sb_wrapped = new_wrapped;
        self.sb_rows = keep_rows;
        self.sb_len = keep;
        self.sb_head = keep % keep_rows;
        self.view_offset = @min(self.view_offset, self.sb_len);
        self.compactions += 1;
        self.dirty = true;
    }

    fn pushScrollback(self: *Terminal, row: u32) void {
        if (self.sb_cap == 0 or self.alt != null) return;
        // Full: try to grow. Once the budget binds, growth stops and the ring
        // simply evicts its oldest row, which is the behaviour that keeps a
        // log-tailing tab from running away.
        if (self.sb_len == self.sb_rows) self.growScrollback();
        if (self.sb_rows == 0) return; // growth failed; drop the row
        const dst = @as(usize, self.sb_head) * self.cols;
        @memcpy(self.sb[dst..][0..self.cols], self.cells[self.idx(row, 0)..][0..self.cols]);
        self.sb_wrapped[self.sb_head] = self.wrapAt(row).*;
        self.sb_head = (self.sb_head + 1) % self.sb_rows;
        if (self.sb_len < self.sb_rows) self.sb_len += 1;
        self.total_scrolled += 1;
        // Keep the viewport anchored to the same text while it is scrolled back.
        if (self.view_offset > 0 and self.view_offset < self.sb_len) self.view_offset += 1;
    }

    /// Row `n` rows above the live screen top; null once past the history.
    pub fn scrollbackRow(self: *const Terminal, n: u32) ?[]const Cell {
        if (n == 0 or n > self.sb_len) return null;
        const slot = (self.sb_head + self.sb_rows - n) % self.sb_rows;
        return self.sb[@as(usize, slot) * self.cols ..][0..self.cols];
    }

    /// Visible row `row`, honouring the scrollback viewport.
    pub fn viewRow(self: *const Terminal, row: u32) []const Cell {
        if (self.view_offset > row) {
            const back = self.view_offset - row;
            if (self.scrollbackRow(back)) |r| return r;
        }
        const live = row - @min(self.view_offset, row);
        return self.cells[self.idx(live, 0)..][0..self.cols];
    }

    pub fn scrollView(self: *Terminal, delta: i32) void {
        const max_off = self.sb_len;
        var off: i64 = @as(i64, self.view_offset) + delta;
        off = std.math.clamp(off, 0, @as(i64, max_off));
        const new: u32 = @intCast(off);
        if (new != self.view_offset) {
            self.view_offset = new;
            self.dirty = true;
        }
    }

    pub fn scrollToBottom(self: *Terminal) void {
        if (self.view_offset != 0) {
            self.view_offset = 0;
            self.dirty = true;
        }
    }

    /// Clears all scrollback history and returns the viewport to the live screen.
    pub fn clearScrollback(self: *Terminal) void {
        self.sb_head = 0;
        self.sb_len = 0;
        self.view_offset = 0;
        self.prompt_head = 0;
        self.prompt_len = 0;
        self.dirty = true;
    }

    // -- screen operations -------------------------------------------------

    fn blankCell(self: *const Terminal) Cell {
        // Erased cells keep the current background (so `clear` on a coloured
        // background fills correctly) but never inherit text attributes.
        return .{ .ch = ' ', .fg = .default, .bg = self.bg, .attrs = .{} };
    }

    fn eraseRange(self: *Terminal, start: usize, end: usize) void {
        const blank = self.blankCell();
        for (self.cells[start..end]) |*c| c.* = blank;
    }

    /// Scrolls the scrolling region up by one, retiring the top row to history
    /// when the region covers the whole screen.
    pub fn scrollUp(self: *Terminal) void {
        self.scrollUpRegion(true);
    }

    /// `to_history` is false for the line-editing operations (IL/DL), which
    /// rearrange the screen rather than advancing past content: rows they push
    /// off the region are discarded, not scrolled back into.
    fn scrollUpRegion(self: *Terminal, to_history: bool) void {
        if (to_history and self.scroll_top == 0 and self.scroll_bot == self.rows - 1) {
            self.pushScrollback(0);
        }
        // Scrolling the whole screen turns the ring: the row that was at the
        // top becomes the one at the bottom, and only it is cleared. That is
        // the common case by far -- every line printed at the bottom of a full
        // screen does it -- and it used to move the whole screen each time.
        //
        // A region narrower than the screen cannot be done that way, since the
        // rows outside it must stay where they are, so it still moves rows.
        if (self.scroll_top == 0 and self.scroll_bot == self.rows - 1) {
            self.row_base = (self.row_base + 1) % self.rows;
        } else if (self.scroll_bot > self.scroll_top) {
            var r = self.scroll_top;
            while (r < self.scroll_bot) : (r += 1) {
                const dst = self.idx(r, 0);
                const src = self.idx(r + 1, 0);
                @memcpy(self.cells[dst..][0..self.cols], self.cells[src..][0..self.cols]);
                self.wrapAt(r).* = self.wrapAt(r + 1).*;
            }
        }
        const last = self.idx(self.scroll_bot, 0);
        self.eraseRange(last, last + self.cols);
        self.wrapAt(self.scroll_bot).* = false;
        self.dirty = true;
    }

    pub fn scrollDown(self: *Terminal) void {
        var r = self.scroll_bot;
        while (r > self.scroll_top) : (r -= 1) {
            const dst = self.idx(r, 0);
            const src = self.idx(r - 1, 0);
            @memcpy(self.cells[dst..][0..self.cols], self.cells[src..][0..self.cols]);
            self.wrapAt(r).* = self.wrapAt(r - 1).*;
        }
        const first = self.idx(self.scroll_top, 0);
        self.eraseRange(first, first + self.cols);
        self.wrapAt(self.scroll_top).* = false;
        self.dirty = true;
    }

    /// LF, IND and NEL: the line ends here, so whatever the row was marked as
    /// stops being a wrap. `newline` itself cannot clear the flag -- the
    /// autowrap path sets it and then calls through here.
    fn lineFeed(self: *Terminal) void {
        self.wrapAt(self.cursor_row).* = false;
        self.newline();
    }

    pub fn newline(self: *Terminal) void {
        self.wrap_pending = false;
        if (self.cursor_row == self.scroll_bot) {
            self.scrollUp();
        } else if (self.cursor_row + 1 < self.rows) {
            self.cursor_row += 1;
        }
    }

    /// Blanks the partner cell when overwriting either half of a double-width character.
    fn clearWideOverlap(self: *Terminal, row: u32, col: u32) void {
        const at = self.idx(row, col);
        const existing = self.cells[at];
        if (existing.ch == 0 and col > 0) {
            const left = self.idx(row, col - 1);
            if (self.cells[left].attrs.wide) self.cells[left] = self.blankCell();
        } else if (existing.attrs.wide and col + 1 < self.cols) {
            const right = self.idx(row, col + 1);
            if (self.cells[right].ch == 0) self.cells[right] = self.blankCell();
        }
    }

    pub fn putChar(self: *Terminal, ch: u21) void {
        if (ch == 0x200D) {
            // Zero-width joiner: absorb the next joined emoji codepoint into
            // the same visual cell span so sequences like 👨‍💻 stay 2 columns.
            self.in_zwj = true;
            return;
        }
        if (ch == 0xFE0F) {
            // Emoji presentation selector: promote text-default emoji symbols
            // (e.g. ⚠️, ⚙️, ✔️) to 2-column width to match modern TUIs.
            self.promoteLastToWide();
            return;
        }
        if (zeroWidth(ch)) return;
        if (self.in_zwj) {
            self.in_zwj = false;
            return;
        }

        self.last_ch = ch;
        const w: u32 = if (self.cols >= 2 and isWide(ch)) 2 else 1;

        if (self.wrap_pending) {
            if (self.auto_wrap) {
                // The row ran out of columns rather than ending: mark it as
                // continuing before `newline` possibly retires it to history.
                self.wrapAt(self.cursor_row).* = true;
                self.cursor_col = 0;
                self.newline();
            } else {
                self.wrap_pending = false;
            }
        }

        if (w == 2) {
            if (self.cursor_col + 1 >= self.cols) {
                if (self.auto_wrap) {
                    self.clearWideOverlap(self.cursor_row, self.cursor_col);
                    self.cells[self.idx(self.cursor_row, self.cursor_col)] = self.blankCell();
                    self.wrapAt(self.cursor_row).* = true;
                    self.cursor_col = 0;
                    self.newline();
                } else {
                    self.cursor_col = self.cols - 2;
                }
            }
            self.clearWideOverlap(self.cursor_row, self.cursor_col);
            self.clearWideOverlap(self.cursor_row, self.cursor_col + 1);
            var attrs = self.attrs;
            attrs.wide = true;
            self.cells[self.idx(self.cursor_row, self.cursor_col)] = .{
                .ch = ch,
                .fg = self.fg,
                .bg = self.bg,
                .attrs = attrs,
                .extra = self.extra,
                .link_id = self.active_link,
            };
            self.cells[self.idx(self.cursor_row, self.cursor_col + 1)] = .{
                .ch = 0,
                .fg = self.fg,
                .bg = self.bg,
                .attrs = .{},
                .extra = self.extra,
                .link_id = self.active_link,
            };
            if (self.cursor_col + 2 >= self.cols) {
                self.cursor_col = self.cols - 1;
                if (self.auto_wrap) self.wrap_pending = true;
            } else {
                self.cursor_col += 2;
            }
            self.dirty = true;
            return;
        }

        self.clearWideOverlap(self.cursor_row, self.cursor_col);
        var attrs = self.attrs;
        attrs.wide = false;
        self.cells[self.idx(self.cursor_row, self.cursor_col)] = .{
            .ch = ch,
            .fg = self.fg,
            .bg = self.bg,
            .attrs = attrs,
            .extra = self.extra,
            .link_id = self.active_link,
        };
        if (self.cursor_col + 1 >= self.cols) {
            if (self.auto_wrap) self.wrap_pending = true;
        } else {
            self.cursor_col += 1;
        }
        self.dirty = true;
    }

    /// Promotes the immediately preceding narrow emoji-capable symbol to width 2
    /// when `U+FE0F` arrives, keeping cursor alignment in sync with wcwidth/TUIs.
    fn promoteLastToWide(self: *Terminal) void {
        if (self.cols < 2 or !emojiTextDefault(self.last_ch)) return;
        const col: u32 = if (self.wrap_pending)
            self.cols - 1
        else if (self.cursor_col > 0)
            self.cursor_col - 1
        else
            return;
        const at = self.idx(self.cursor_row, col);
        const prev = self.cells[at];
        if (prev.ch != self.last_ch or prev.attrs.wide) return;

        if (col + 1 >= self.cols) {
            if (!self.auto_wrap) return;
            // Move the symbol onto the next row where both columns fit.
            self.cells[at] = self.blankCell();
            self.wrapAt(self.cursor_row).* = true;
            self.cursor_col = 0;
            self.newline();
            var attrs = prev.attrs;
            attrs.wide = true;
            self.cells[self.idx(self.cursor_row, 0)] = .{
                .ch = prev.ch,
                .fg = prev.fg,
                .bg = prev.bg,
                .attrs = attrs,
                .extra = prev.extra,
                .link_id = prev.link_id,
            };
            self.cells[self.idx(self.cursor_row, 1)] = .{
                .ch = 0,
                .fg = prev.fg,
                .bg = prev.bg,
                .attrs = .{},
                .extra = prev.extra,
                .link_id = prev.link_id,
            };
            if (self.cols == 2) {
                self.cursor_col = 1;
                self.wrap_pending = true;
            } else {
                self.cursor_col = 2;
            }
        } else {
            self.clearWideOverlap(self.cursor_row, col + 1);
            self.cells[at].attrs.wide = true;
            self.cells[self.idx(self.cursor_row, col + 1)] = .{
                .ch = 0,
                .fg = prev.fg,
                .bg = prev.bg,
                .attrs = .{},
            };
            if (col + 2 >= self.cols) {
                self.cursor_col = self.cols - 1;
                if (self.auto_wrap) self.wrap_pending = true;
            } else {
                self.cursor_col = col + 2;
            }
        }
        self.dirty = true;
    }

    /// Symbols that default to 1 column in text presentation but widen to 2
    /// columns when followed by U+FE0F (emoji presentation selector).
    fn emojiTextDefault(cp: u21) bool {
        return switch (cp) {
            0x00A9,
            0x00AE, // © ®
            0x203C,
            0x2049, // ‼ ⁉
            0x2122,
            0x2139, // ™ ℹ
            0x2194...0x2199,
            0x21A9...0x21AA, // arrows
            0x2328,
            0x23CF,
            0x23ED...0x23EF,
            0x23F1...0x23F2, // media/tech
            0x24C2, // Ⓜ
            0x25AA...0x25AB,
            0x25B6,
            0x25C0,
            0x25FB...0x25FC, // geometric
            0x2600...0x2604,
            0x260E,
            0x2611,
            0x2618,
            0x261D,
            0x2620,
            0x2622...0x2623,
            0x2626,
            0x262A,
            0x262E...0x262F,
            0x2638...0x263A,
            0x2640,
            0x2642,
            0x265F...0x2660,
            0x2663,
            0x2665...0x2666,
            0x2668,
            0x267B,
            0x267E,
            0x2692,
            0x2694...0x2697,
            0x2699,
            0x269B...0x269C,
            0x26A0,
            0x26A7,
            0x26B0...0x26B1,
            0x26C8,
            0x26CF,
            0x26D1,
            0x26D3,
            0x26E9,
            0x26F0...0x26F1,
            0x26F4,
            0x26F7...0x26F9,
            0x2702,
            0x2708...0x2709,
            0x270C...0x270D,
            0x270F,
            0x2712,
            0x2714,
            0x2716,
            0x271D,
            0x2721,
            0x2733...0x2734,
            0x2744,
            0x2747,
            0x2763...0x2764,
            0x27A1,
            0x2934...0x2935,
            0x2B05...0x2B07,
            0x3030,
            0x303D,
            0x3297,
            0x3299,
            => true,
            else => false,
        };
    }

    /// Characters that occupy two terminal columns (East Asian Wide, Fullwidth,
    /// and Emoji_Presentation codepoints per Unicode / wcwidth).
    pub fn isWide(cp: u21) bool {
        if (cp < 0x1100) return false;
        return switch (cp) {
            0x1100...0x115F, // Hangul Jamo init. consonants
            0x231A...0x231B, // ⌚ ⌛
            0x2329...0x232A, // 〈 〉
            0x23E9...0x23EC,
            0x23F0,
            0x23F3, // ⏩..⏬ ⏰ ⏳
            0x25FD...0x25FE, // ◽ ◾
            0x2614...0x2615, // ☔ ☕
            0x2648...0x2653, // zodiac
            0x267F,
            0x2693,
            0x26A1, // ♿ ⚓ ⚡
            0x26AA...0x26AB, // ⚪ ⚫
            0x26BD...0x26BE, // ⚽ ⚾
            0x26C4...0x26C5, // ⛄ ⛅
            0x26CE,
            0x26D4,
            0x26EA, // ⛎ ⛔ ⛪
            0x26F2...0x26F3,
            0x26F5,
            0x26FA,
            0x26FD, // ⛲ ⛳ ⛵ ⛺ ⛽
            0x2705,
            0x270A...0x270B,
            0x2728, // ✅ ✊ ✋ ✨
            0x274C,
            0x274E,
            0x2753...0x2755,
            0x2757, // ❌ ❎ ❓..❕ ❗
            0x2795...0x2797,
            0x27B0,
            0x27BF, // ➕..➗ ➰ ➿
            0x2B1B...0x2B1C,
            0x2B50,
            0x2B55, // ⬛ ⬜ ⭐ ⭕
            0x2E80...0x303E, // CJK Radicals .. Ideographic Space
            0x3041...0x33FF, // Hiragana, Katakana, CJK Compatibility
            0x3400...0x4DBF, // CJK Extension A
            0x4E00...0xA4CF, // CJK Unified Ideographs + Yi
            0xA960...0xA97C, // Hangul Jamo Extended-A
            0xAC00...0xD7A3, // Hangul Syllables
            0xF900...0xFAFF, // CJK Compatibility Ideographs
            0xFE10...0xFE19, // Vertical forms
            0xFE30...0xFE6B, // CJK Compatibility Forms
            0xFF01...0xFF60, // Fullwidth ASCII variants
            0xFFE0...0xFFE6, // Fullwidth symbol variants
            0x1F004,
            0x1F0CF, // 🀄 🃏
            0x1F18E,
            0x1F191...0x1F19A, // 🆎 🆑..🆚
            0x1F1E6...0x1F1FF, // Regional indicator flags
            0x1F200...0x1F251, // Enclosed Ideographic Supplement
            0x1F300...0x1F64F, // Misc Symbols & Pictographs, Emoticons
            0x1F680...0x1F6FF, // Transport & Map
            0x1F7E0...0x1F7EB, // Coloured geometric circles/squares
            0x1F900...0x1F9FF, // Supplemental Symbols & Pictographs
            0x1FA70...0x1FAFF, // Symbols & Pictographs Extended-A
            0x20000...0x3FFFD, // CJK Extensions B..I
            => true,
            else => false,
        };
    }

    /// Codepoints that modify the character before them instead of taking a
    /// cell: emoji presentation selectors (the U+FE0F in "✔️"), joiners, skin
    /// tones, tag sequences and combining marks. Given a cell each, they would
    /// draw as replacement boxes or desync line wrapping.
    fn zeroWidth(cp: u21) bool {
        return switch (cp) {
            0x00AD, // soft hyphen
            0x0300...0x036F, // combining diacritics
            0x0483...0x0489, // Cyrillic combining marks
            0x0591...0x05BD,
            0x05BF,
            0x05C1...0x05C2,
            0x05C4...0x05C5,
            0x05C7, // Hebrew marks
            0x0610...0x061A,
            0x064B...0x065F,
            0x0670, // Arabic marks
            0x1160...0x11FF, // Hangul Jamo medial/final
            0x1AB0...0x1AFF, // Combining Diacritical Marks Extended
            0x1DC0...0x1DFF, // Combining Diacritical Marks Supplement
            0x200B...0x200F, // zero-width space, joiners, direction marks
            0x202A...0x202E, // bidi embedding/override
            0x2060...0x206F, // word joiner, invisible operators, bidi isolates
            0x20D0...0x20FF, // combining marks for symbols (keycap U+20E3)
            0xFE00...0xFE0F, // variation selectors
            0xFE20...0xFE2F, // combining half marks
            0xFEFF, // byte order mark
            0x1F3FB...0x1F3FF, // emoji skin tones
            0xE0000...0xE007F, // tags (subdivision flags)
            0xE0100...0xE01EF, // variation selectors supplement
            => true,
            else => false,
        };
    }

    fn backspace(self: *Terminal) void {
        self.wrap_pending = false;
        if (self.cursor_col > 0) self.cursor_col -= 1;
    }

    fn tab(self: *Terminal) void {
        self.forwardTab(1);
    }

    fn forwardTab(self: *Terminal, n: u32) void {
        self.wrap_pending = false;
        var rem = n;
        while (rem > 0 and self.cursor_col + 1 < self.cols) : (rem -= 1) {
            const next = ((self.cursor_col / 8) + 1) * 8;
            self.cursor_col = @min(next, self.cols - 1);
        }
    }

    fn backTab(self: *Terminal, n: u32) void {
        self.wrap_pending = false;
        var rem = n;
        while (rem > 0 and self.cursor_col > 0) : (rem -= 1) {
            self.cursor_col = ((self.cursor_col - 1) / 8) * 8;
        }
    }

    pub fn eraseInDisplay(self: *Terminal, mode: u32) void {
        switch (mode) {
            // A row is still one run, but the screen is not: rows are held in
            // a ring, so anything spanning them is done a row at a time.
            0 => {
                const from = self.idx(self.cursor_row, 0);
                self.eraseRange(from + self.cursor_col, from + self.cols);
                self.wrapAt(self.cursor_row).* = false;
                var r = self.cursor_row + 1;
                while (r < self.rows) : (r += 1) self.eraseRow(r);
            },
            1 => {
                var r: u32 = 0;
                while (r < self.cursor_row) : (r += 1) self.eraseRow(r);
                const from = self.idx(self.cursor_row, 0);
                self.eraseRange(from, from + self.cursor_col + 1);
            },
            2 => {
                self.eraseRange(0, self.cells.len);
                @memset(self.wrapped, false);
            },
            3 => {
                self.eraseRange(0, self.cells.len);
                @memset(self.wrapped, false);
                self.sb_len = 0;
                self.sb_head = 0;
                self.view_offset = 0;
            },
            else => {},
        }
        self.dirty = true;
    }

    /// Blanks one row and forgets that it continued anywhere.
    fn eraseRow(self: *Terminal, row: u32) void {
        const at = self.idx(row, 0);
        self.eraseRange(at, at + self.cols);
        // A blank row continues nothing. The old whole-screen erase left this
        // flag standing on the rows above the cursor, which reflow would then
        // read as a line running on into the next.
        self.wrapAt(row).* = false;
    }

    pub fn eraseInLine(self: *Terminal, mode: u32) void {
        const row_start = self.idx(self.cursor_row, 0);
        const row_end = row_start + self.cols;
        const cur = row_start + self.cursor_col;
        switch (mode) {
            0 => {
                self.eraseRange(cur, row_end);
                self.wrapAt(self.cursor_row).* = false;
            },
            1 => self.eraseRange(row_start, cur + 1),
            2 => {
                self.eraseRange(row_start, row_end);
                self.wrapAt(self.cursor_row).* = false;
            },
            else => {},
        }
        self.dirty = true;
    }

    /// ICH: shifts the rest of the line right, inserting `n` blanks.
    fn insertChars(self: *Terminal, n: u32) void {
        const count = @min(n, self.cols - self.cursor_col);
        const row = self.idx(self.cursor_row, 0);
        var c = self.cols;
        while (c > self.cursor_col + count) {
            c -= 1;
            self.cells[row + c] = self.cells[row + c - count];
        }
        self.eraseRange(row + self.cursor_col, row + self.cursor_col + count);
        self.dirty = true;
    }

    /// DCH: shifts the rest of the line left over `n` characters.
    fn deleteChars(self: *Terminal, n: u32) void {
        const count = @min(n, self.cols - self.cursor_col);
        const row = self.idx(self.cursor_row, 0);
        var c = self.cursor_col;
        while (c + count < self.cols) : (c += 1) {
            self.cells[row + c] = self.cells[row + c + count];
        }
        self.eraseRange(row + self.cols - count, row + self.cols);
        self.dirty = true;
    }

    /// ECH: overwrites `n` characters with blanks, leaving the cursor put.
    fn eraseChars(self: *Terminal, n: u32) void {
        const count = @min(n, self.cols - self.cursor_col);
        const start = self.idx(self.cursor_row, self.cursor_col);
        self.eraseRange(start, start + count);
        self.dirty = true;
    }

    /// IL / DL, which operate within the scrolling region.
    fn insertLines(self: *Terminal, n: u32) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bot) return;
        const saved_top = self.scroll_top;
        self.scroll_top = self.cursor_row;
        for (0..@min(n, self.scroll_bot - self.cursor_row + 1)) |_| self.scrollDown();
        self.scroll_top = saved_top;
    }

    fn deleteLines(self: *Terminal, n: u32) void {
        if (self.cursor_row < self.scroll_top or self.cursor_row > self.scroll_bot) return;
        const saved_top = self.scroll_top;
        self.scroll_top = self.cursor_row;
        for (0..@min(n, self.scroll_bot - self.cursor_row + 1)) |_| self.scrollUpRegion(false);
        self.scroll_top = saved_top;
    }

    pub fn resetAttrs(self: *Terminal) void {
        self.fg = .default;
        self.bg = .default;
        self.attrs = .{};
        self.extra = .{};
    }

    pub fn reset(self: *Terminal) void {
        self.resetAttrs();
        self.leaveAltScreen();
        self.row_base = 0;
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.cursor_visible = true;
        self.cursor_style = .block;
        self.cursor_blink = false;
        self.bracketed_paste = false;
        self.mouse = .{};
        self.wrap_pending = false;
        self.auto_wrap = true;
        self.sync_output = false;
        self.last_ch = 0;
        self.in_zwj = false;
        self.reply_len = 0;
        self.scroll_top = 0;
        self.scroll_bot = self.rows - 1;
        self.saved = .{};
        self.eraseRange(0, self.cells.len);
        @memset(self.wrapped, false);
        self.prompt_head = 0;
        self.prompt_len = 0;
        self.command_done = false;
        self.active_link = 0;
        self.kitty_len = 0;
        self.alt_kitty_len = 0;
        self.dirty = true;
    }

    fn enterAltScreen(self: *Terminal) void {
        if (self.alt != null) return;
        const alt = self.gpa.alloc(Cell, self.cells.len) catch return;
        const alt_wrapped = self.gpa.alloc(bool, self.rows) catch {
            self.gpa.free(alt);
            return;
        };
        @memset(alt, Cell.blank);
        self.alt_saved = .{
            .row = self.cursor_row,
            .col = self.cursor_col,
            .fg = self.fg,
            .bg = self.bg,
            .attrs = self.attrs,
        };
        // `alt` holds the buffer being swapped out; `cells` stays the live one.
        @memcpy(alt, self.cells);
        @memcpy(alt_wrapped, self.wrapped);
        self.alt = alt;
        self.gpa.free(self.alt_wrapped);
        self.alt_wrapped = alt_wrapped;
        // `alt` is the raw buffer, so the ring it was laid out with has to be
        // kept with it. The screen being entered starts unturned.
        self.alt_base = self.row_base;
        self.row_base = 0;
        self.eraseRange(0, self.cells.len);
        @memset(self.wrapped, false);
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.view_offset = 0;
        self.alt_kitty_len = 0;
        self.dirty = true;
    }

    fn leaveAltScreen(self: *Terminal) void {
        const alt = self.alt orelse return;
        self.alt_kitty_len = 0;
        @memcpy(self.cells, alt);
        self.row_base = self.alt_base;
        @memcpy(self.wrapped, self.alt_wrapped[0..@min(self.alt_wrapped.len, self.wrapped.len)]);
        self.gpa.free(alt);
        self.gpa.free(self.alt_wrapped);
        self.alt_wrapped = &.{};
        self.alt = null;
        self.cursor_row = @min(self.alt_saved.row, self.rows - 1);
        self.cursor_col = @min(self.alt_saved.col, self.cols - 1);
        self.fg = self.alt_saved.fg;
        self.bg = self.alt_saved.bg;
        self.attrs = self.alt_saved.attrs;
        // Whatever asked for the mouse asked for it while it owned the screen,
        // and it does not own it any more. A full-screen program that is
        // interrupted often restores the screen and forgets the mouse, and the
        // terminal then keeps reporting clicks to a shell that has no idea
        // what they are -- which prints them, so a stray click leaves
        // something like `51;66;7M` sitting on the command line.
        self.mouse = .{};
        self.dirty = true;
    }

    pub fn onAltScreen(self: *const Terminal) bool {
        return self.alt != null;
    }

    pub fn titleSlice(self: *const Terminal) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn cwdSlice(self: *const Terminal) []const u8 {
        return self.cwd[0..self.cwd_len];
    }

    pub fn linkUrl(self: *const Terminal, id: u16) ?[]const u8 {
        const lp = self.links orelse return null;
        return lp.get(id);
    }

    /// Active Kitty Keyboard Protocol progressive-enhancement flags (0 = legacy).
    pub fn kittyFlags(self: *const Terminal) u8 {
        if (self.alt != null) {
            return if (self.alt_kitty_len > 0) self.alt_kitty_stack[self.alt_kitty_len - 1] else 0;
        }
        return if (self.kitty_len > 0) self.kitty_stack[self.kitty_len - 1] else 0;
    }

    fn handleKittyKeyboard(self: *Terminal, private: u8) void {
        const stack = if (self.alt != null) &self.alt_kitty_stack else &self.kitty_stack;
        const len = if (self.alt != null) &self.alt_kitty_len else &self.kitty_len;
        switch (private) {
            '?' => {
                var tmp: [16]u8 = undefined;
                const flags = if (len.* > 0) stack[len.* - 1] else 0;
                const reply = std.mem.print(&tmp, "\x1b[?{d}u", .{flags}) catch return;
                self.queueReply(reply);
            },
            '>' => {
                const flags: u8 = @intCast(self.paramRaw(0, 0) & 0x1F);
                if (len.* == stack.len) {
                    std.mem.copyForwards(u8, stack[0 .. stack.len - 1], stack[1..]);
                    stack[stack.len - 1] = flags;
                } else {
                    stack[len.*] = flags;
                    len.* += 1;
                }
            },
            '<' => {
                const count: u8 = @intCast(@min(self.param(0, 1), stack.len));
                len.* -|= count;
            },
            '=' => {
                const flags: u8 = @intCast(self.paramRaw(0, 0) & 0x1F);
                const mode = self.param(1, 1);
                if (len.* == 0) {
                    stack[0] = 0;
                    len.* = 1;
                }
                const top = &stack[len.* - 1];
                switch (mode) {
                    1 => top.* = flags,
                    2 => top.* |= flags,
                    3 => top.* &= ~flags,
                    else => {},
                }
            },
            else => {},
        }
    }

    fn recordPrompt(self: *Terminal) void {
        const line_id = self.total_scrolled + self.cursor_row;
        // Avoid duplicate entries when a shell repaints the same prompt line.
        if (self.prompt_len > 0) {
            const last = (self.prompt_head + MAX_PROMPTS - 1) % MAX_PROMPTS;
            if (self.prompt_rows[last] == line_id) return;
        }
        self.prompt_rows[self.prompt_head] = line_id;
        self.prompt_head = (self.prompt_head + 1) % MAX_PROMPTS;
        if (self.prompt_len < MAX_PROMPTS) self.prompt_len += 1;
    }

    /// Scrolls the viewport up to the nearest earlier OSC 133;A prompt mark.
    /// Returns true if the viewport moved.
    pub fn jumpPrevPrompt(self: *Terminal) bool {
        if (self.prompt_len == 0 or self.alt != null) return false;
        const oldest = self.total_scrolled -| self.sb_len;
        const cur_top = self.total_scrolled -| self.view_offset;
        var best: ?u64 = null;
        for (0..self.prompt_len) |k| {
            const pos = (self.prompt_head + MAX_PROMPTS - 1 - k) % MAX_PROMPTS;
            const row_id = self.prompt_rows[pos];
            if (row_id < oldest) continue;
            if (row_id < cur_top) {
                best = row_id;
                break;
            }
        }
        const target = best orelse return false;
        const new_off: u32 = @intCast(@min(self.total_scrolled -| target, self.sb_len));
        if (new_off == self.view_offset) return false;
        self.view_offset = new_off;
        self.dirty = true;
        return true;
    }

    /// Scrolls the viewport down to the nearest later OSC 133;A prompt mark,
    /// or back to the live screen when already at or past the newest prompt.
    pub fn jumpNextPrompt(self: *Terminal) bool {
        if (self.view_offset == 0 or self.alt != null) return false;
        const cur_top = self.total_scrolled -| self.view_offset;
        var best: ?u64 = null;
        const start = (self.prompt_head + MAX_PROMPTS - self.prompt_len) % MAX_PROMPTS;
        for (0..self.prompt_len) |k| {
            const pos = (start + k) % MAX_PROMPTS;
            const row_id = self.prompt_rows[pos];
            if (row_id > cur_top and row_id <= self.total_scrolled) {
                best = row_id;
                break;
            }
        }
        const new_off: u32 = if (best) |target|
            @intCast(@min(self.total_scrolled -| target, self.sb_len))
        else
            0;
        if (new_off == self.view_offset) return false;
        self.view_offset = new_off;
        self.dirty = true;
        return true;
    }

    // -- zero-alloc scrollback search --------------------------------------

    fn foldAscii(cp: u21) u21 {
        return if (cp >= 'A' and cp <= 'Z') cp + ('a' - 'A') else cp;
    }

    /// Decodes a UTF-8 search query into case-folded codepoints on the stack.
    pub fn decodeSearchNeedle(query: []const u8, out: *[MAX_SEARCH_QUERY]u21) []const u21 {
        if (query.len == 0) return out[0..0];
        var view = std.unicode.Utf8View.init(query) catch return out[0..0];
        var it = view.iterator();
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
            if (n >= out.len) break;
            out[n] = foldAscii(cp);
            n += 1;
        }
        return out[0..n];
    }

    /// Returns the cells for an absolute row (`0..sb_len + rows`).
    pub fn absRowCells(self: *const Terminal, abs_row: u32) ?[]const Cell {
        if (abs_row < self.sb_len) {
            return self.scrollbackRow(self.sb_len - abs_row);
        }
        const live = abs_row - self.sb_len;
        if (live >= self.rows) return null;
        return self.cells[self.idx(live, 0)..][0..self.cols];
    }

    /// Finds the next case-insensitive occurrence of `needle` in `cells` at or
    /// after `from_col`, skipping wide-char continuation spacers.
    pub fn findRowMatch(
        cells: []const Cell,
        needle: []const u21,
        from_col: u32,
    ) ?struct { start: u32, end: u32 } {
        if (needle.len == 0 or from_col >= cells.len) return null;
        var col: u32 = from_col;
        while (col < cells.len) : (col += 1) {
            if (cells[col].ch == 0) continue;
            if (foldAscii(cells[col].ch) != needle[0]) continue;
            var cur = col;
            var matched: usize = 0;
            while (matched < needle.len and cur < cells.len) {
                if (cells[cur].ch == 0) {
                    cur += 1;
                    continue;
                }
                if (foldAscii(cells[cur].ch) != needle[matched]) break;
                matched += 1;
                cur += 1;
                if (cur < cells.len and cells[cur].ch == 0) cur += 1;
            }
            if (matched == needle.len) return .{ .start = col, .end = cur };
        }
        return null;
    }

    /// Streams across scrollback + screen with zero allocations, returning total
    /// matches and the match at `wanted_idx` (or the newest match when null).
    pub fn searchQuery(self: *const Terminal, query: []const u8, wanted_idx: ?u32) SearchSummary {
        var needle_buf: [MAX_SEARCH_QUERY]u21 = undefined;
        const needle = decodeSearchNeedle(query, &needle_buf);
        if (needle.len == 0) return .{};

        const total_rows = self.sb_len + self.rows;
        var total: u32 = 0;
        var picked: ?SearchMatch = null;
        var last_match: ?SearchMatch = null;

        var abs_row: u32 = 0;
        while (abs_row < total_rows) : (abs_row += 1) {
            const cells = self.absRowCells(abs_row) orelse continue;
            var col: u32 = 0;
            while (findRowMatch(cells, needle, col)) |m| {
                const hit = SearchMatch{
                    .abs_row = abs_row,
                    .start_col = m.start,
                    .end_col = m.end,
                };
                if (wanted_idx) |want| {
                    if (total == want) picked = hit;
                }
                last_match = hit;
                total += 1;
                col = m.end;
            }
        }

        if (total == 0) return .{};
        if (wanted_idx) |want| {
            if (picked) |hit| {
                return .{ .total = total, .current_idx = want, .current = hit };
            }
        }
        return .{ .total = total, .current_idx = total - 1, .current = last_match };
    }

    /// Brings `abs_row` into view (centred when off-screen) without moving the
    /// viewport if the row is already visible.
    pub fn scrollToAbsRow(self: *Terminal, abs_row: u32) void {
        if (self.alt != null) return;
        const top = self.sb_len -| self.view_offset;
        const bot = top + self.rows;
        if (abs_row >= top and abs_row < bot) return;
        const desired_top = abs_row -| (self.rows / 2);
        const new_off: u32 = if (desired_top >= self.sb_len)
            0
        else
            @min(self.sb_len - desired_top, self.sb_len);
        if (new_off != self.view_offset) {
            self.view_offset = new_off;
            self.dirty = true;
        }
    }

    // -- colour resolution -------------------------------------------------

    /// Resolves a cell's colours against `th`, applying bold-bright, inverse and dim.
    pub fn resolve(cell: Cell, th: *const theme.Theme) struct { fg: u32, bg: u32 } {
        const fg_color: Color = if (cell.attrs.bold) switch (cell.fg) {
            .indexed => |i| if (i < 8) .{ .indexed = i + 8 } else cell.fg,
            else => cell.fg,
        } else cell.fg;
        var fg = resolveColor(fg_color, th, th.fg);
        var bg = resolveColor(cell.bg, th, th.bg);
        if (cell.attrs.inverse) std.mem.swap(u32, &fg, &bg);
        if (cell.attrs.hidden) fg = bg;
        if (cell.attrs.dim) fg = blend(fg, bg, 0.55);
        return .{ .fg = fg, .bg = bg };
    }

    fn resolveColor(c: Color, th: *const theme.Theme, fallback: u32) u32 {
        return switch (c) {
            .default => fallback,
            .rgb => |v| (@as(u32, v[0]) << 16) | (@as(u32, v[1]) << 8) | v[2],
            .indexed => |i| xterm256(i, th),
        };
    }

    /// The xterm 256-colour cube: 0-15 from the theme, 16-231 a 6x6x6 cube,
    /// 232-255 a 24-step greyscale ramp.
    pub fn xterm256(i: u8, th: *const theme.Theme) u32 {
        if (i < 16) return th.ansi[i];
        if (i < 232) {
            const n = i - 16;
            const levels = [_]u32{ 0, 95, 135, 175, 215, 255 };
            const r = levels[n / 36];
            const g = levels[(n / 6) % 6];
            const b = levels[n % 6];
            // Tempered: the raw cube's primaries are far more saturated than
            // anything in the theme's own palette and glare beside it.
            return theme.temper((r << 16) | (g << 8) | b);
        }
        const v: u32 = 8 + @as(u32, i - 232) * 10;
        return (v << 16) | (v << 8) | v;
    }

    pub fn blend(a: u32, b: u32, t: f32) u32 {
        const mix = struct {
            fn f(x: u32, y: u32, k: f32) u32 {
                const fx = @as(f32, @floatFromInt(x));
                const fy = @as(f32, @floatFromInt(y));
                return @intFromFloat(@round(fx * k + fy * (1 - k)));
            }
        }.f;
        const r = mix((a >> 16) & 0xff, (b >> 16) & 0xff, t);
        const g = mix((a >> 8) & 0xff, (b >> 8) & 0xff, t);
        const bl = mix(a & 0xff, b & 0xff, t);
        return (r << 16) | (g << 8) | bl;
    }

    // -- parser ------------------------------------------------------------

    /// Feeds bytes from the pty. Safe to call with a sequence split anywhere.
    pub fn write(self: *Terminal, buf: []const u8) void {
        var i: usize = 0;
        while (i < buf.len) {
            if (self.state == .ground and self.utf8_need == 0 and !self.in_zwj) {
                const consumed = self.writeAsciiRun(buf[i..]);
                if (consumed > 0) {
                    i += consumed;
                    continue;
                }
            }
            self.feed(buf[i]);
            i += 1;
        }
    }

    /// Scans the longest prefix of printable ASCII bytes (`0x20..0x7E`) using
    /// 16-byte SIMD vectors so bulk output bypasses the per-byte UTF-8 path.
    fn scanAsciiRun(buf: []const u8) usize {
        var i: usize = 0;
        const Vec = @Vector(16, u8);
        const lo: Vec = @splat(0x20);
        const hi: Vec = @splat(0x7E);
        while (i + 16 <= buf.len) {
            const chunk: Vec = buf[i..][0..16].*;
            const ok = (chunk >= lo) & (chunk <= hi);
            if (std.simd.firstIndexOfValue(ok, false)) |stop| {
                return i + stop;
            }
            i += 16;
        }
        while (i < buf.len) : (i += 1) {
            const b = buf[i];
            if (b < 0x20 or b > 0x7E) break;
        }
        return i;
    }

    /// Writes a contiguous printable ASCII run straight into the cell grid,
    /// matching `putChar` semantics (pending wrap, autowrap, wide overlaps).
    fn writeAsciiRun(self: *Terminal, buf: []const u8) usize {
        if (self.cols == 0) return 0;
        const run_len = scanAsciiRun(buf);
        if (run_len == 0) return 0;

        var attrs = self.attrs;
        attrs.wide = false;

        var pos: usize = 0;
        while (pos < run_len) {
            if (self.wrap_pending) {
                if (self.auto_wrap) {
                    self.wrapAt(self.cursor_row).* = true;
                    self.cursor_col = 0;
                    self.newline();
                } else {
                    self.wrap_pending = false;
                }
            }

            const c0 = self.cursor_col;
            const avail: usize = self.cols - c0;
            const take: usize = @min(run_len - pos, avail);
            const row_start = self.idx(self.cursor_row, 0);
            const row_cells = self.cells[row_start .. row_start + self.cols];

            // Clear wide-char partners only at the two edges of the run; any
            // wide character completely inside `[c0, c0 + take)` is overwritten
            // in full.
            if (c0 > 0 and row_cells[c0].ch == 0 and row_cells[c0 - 1].attrs.wide) {
                row_cells[c0 - 1] = self.blankCell();
            }
            const last_col = c0 + @as(u32, @intCast(take)) - 1;
            if (last_col + 1 < self.cols and row_cells[last_col].attrs.wide and row_cells[last_col + 1].ch == 0) {
                row_cells[last_col + 1] = self.blankCell();
            }

            const slice = buf[pos .. pos + take];
            for (slice, 0..) |b, k| {
                row_cells[c0 + @as(u32, @intCast(k))] = .{
                    .ch = b,
                    .fg = self.fg,
                    .bg = self.bg,
                    .attrs = attrs,
                    .extra = self.extra,
                    .link_id = self.active_link,
                };
            }

            self.last_ch = slice[take - 1];
            if (c0 + @as(u32, @intCast(take)) >= self.cols) {
                self.cursor_col = self.cols - 1;
                if (self.auto_wrap) self.wrap_pending = true;
            } else {
                self.cursor_col = c0 + @as(u32, @intCast(take));
            }
            self.dirty = true;
            pos += take;
        }
        return run_len;
    }

    fn feed(self: *Terminal, byte: u8) void {
        switch (self.state) {
            .ground => self.feedGround(byte),
            .esc => self.feedEsc(byte),
            .csi => self.feedCsi(byte),
            .osc => self.feedOsc(byte),
            .dcs => self.feedString(byte),
            .charset => self.state = .ground,
        }
    }

    fn feedGround(self: *Terminal, byte: u8) void {
        if (self.utf8_need > 0) {
            if (byte & 0xC0 == 0x80) {
                self.utf8[self.utf8_len] = byte;
                self.utf8_len += 1;
                if (self.utf8_len == self.utf8_need) {
                    const cp = std.unicode.utf8Decode(self.utf8[0..self.utf8_len]) catch
                        std.unicode.replacement_character;
                    self.utf8_len = 0;
                    self.utf8_need = 0;
                    self.putChar(cp);
                }
                return;
            }
            // Malformed: abandon the partial sequence and reprocess this byte.
            self.utf8_len = 0;
            self.utf8_need = 0;
            self.putChar(std.unicode.replacement_character);
        }

        switch (byte) {
            0x00 => {},
            0x07 => self.bell = true,
            0x08 => self.backspace(),
            0x09 => self.tab(),
            0x0A, 0x0B, 0x0C => self.lineFeed(),
            0x0D => {
                self.cursor_col = 0;
                self.wrap_pending = false;
            },
            0x0E, 0x0F => {}, // shift out / shift in: charsets are not tracked
            0x1B => {
                // Do not snap scrollback to bottom on output ESC bytes: users
                // scrolled up to read history should stay put while background
                // commands or TUIs emit ANSI sequences.
                self.state = .esc;
            },
            0x7F => {}, // DEL is ignored, as on a real terminal
            else => {
                if (byte < 0x20) return;
                if (byte < 0x80) {
                    self.putChar(byte);
                    return;
                }
                const need = std.unicode.utf8ByteSequenceLength(byte) catch {
                    self.putChar(std.unicode.replacement_character);
                    return;
                };
                self.utf8[0] = byte;
                self.utf8_len = 1;
                self.utf8_need = @intCast(need);
            },
        }
    }

    fn feedEsc(self: *Terminal, byte: u8) void {
        switch (byte) {
            '[' => {
                self.params = @splat(0);
                self.param_sep = @splat(0);
                self.param_count = 0;
                self.param_active = false;
                self.csi_private = 0;
                self.csi_intermediate = 0;
                self.state = .csi;
            },
            ']' => {
                self.osc_len = 0;
                self.osc52 = false;
                self.state = .osc;
            },
            'P', 'X', '^', '_' => self.state = .dcs,
            '(', ')', '*', '+' => self.state = .charset,
            'c' => {
                self.reset();
                self.state = .ground;
            },
            '7' => {
                self.saveCursor();
                self.state = .ground;
            },
            '8' => {
                self.restoreCursor();
                self.state = .ground;
            },
            'D' => {
                self.lineFeed();
                self.state = .ground;
            },
            'E' => {
                self.cursor_col = 0;
                self.lineFeed();
                self.state = .ground;
            },
            'M' => {
                // Reverse index: scroll down when already at the top margin.
                self.wrap_pending = false;
                if (self.cursor_row == self.scroll_top) {
                    self.scrollDown();
                } else if (self.cursor_row > 0) {
                    self.cursor_row -= 1;
                }
                self.state = .ground;
            },
            else => self.state = .ground,
        }
    }

    fn feedCsi(self: *Terminal, byte: u8) void {
        switch (byte) {
            '0'...'9' => {
                if (self.param_count < MAX_PARAMS) {
                    if (!self.param_active) {
                        self.params[self.param_count] = 0;
                        self.param_count += 1;
                        self.param_active = true;
                    }
                    const p = &self.params[self.param_count - 1];
                    // Saturate rather than wrap on absurd parameter values.
                    p.* = std.math.mul(u32, p.*, 10) catch std.math.maxInt(u32);
                    p.* = std.math.add(u32, p.*, byte - '0') catch std.math.maxInt(u32);
                }
            },
            ';', ':' => {
                if (!self.param_active and self.param_count < MAX_PARAMS) {
                    self.params[self.param_count] = 0;
                    self.param_count += 1;
                }
                if (self.param_count < MAX_PARAMS) {
                    self.param_sep[self.param_count] = byte;
                }
                self.param_active = false;
            },
            '?', '>', '<', '=' => self.csi_private = byte,
            0x20...0x2F => self.csi_intermediate = byte,
            0x40...0x7E => {
                self.dispatchCsi(byte);
                self.state = .ground;
            },
            else => self.state = .ground,
        }
    }

    /// Parameter `n`, defaulting to `def` when absent or zero.
    fn param(self: *const Terminal, n: usize, def: u32) u32 {
        if (n >= self.param_count) return def;
        const v = self.params[n];
        return if (v == 0) def else v;
    }

    fn paramRaw(self: *const Terminal, n: usize, def: u32) u32 {
        if (n >= self.param_count) return def;
        return self.params[n];
    }

    fn dispatchCsi(self: *Terminal, final: u8) void {
        if (self.csi_intermediate != 0) {
            // DECSCUSR (`CSI Ps SP q`): set cursor shape and blink state.
            if (self.csi_intermediate == ' ' and self.csi_private == 0 and final == 'q') {
                switch (self.paramRaw(0, 0)) {
                    0 => {
                        self.cursor_style = .block;
                        self.cursor_blink = false;
                    },
                    1 => {
                        self.cursor_style = .block;
                        self.cursor_blink = true;
                    },
                    2 => {
                        self.cursor_style = .block;
                        self.cursor_blink = false;
                    },
                    3 => {
                        self.cursor_style = .underline;
                        self.cursor_blink = true;
                    },
                    4 => {
                        self.cursor_style = .underline;
                        self.cursor_blink = false;
                    },
                    5 => {
                        self.cursor_style = .bar;
                        self.cursor_blink = true;
                    },
                    6 => {
                        self.cursor_style = .bar;
                        self.cursor_blink = false;
                    },
                    else => return,
                }
                self.dirty = true;
            } else if (self.csi_intermediate == '$' and self.csi_private == '?' and final == 'p') {
                // DECRQM (`CSI ? Ps $ p`): report DEC private mode status.
                self.replyPrivateMode(self.paramRaw(0, 0));
            }
            return;
        }

        if (self.csi_private == '?') {
            switch (final) {
                'h' => self.setPrivateMode(true),
                'l' => self.setPrivateMode(false),
                'u' => self.handleKittyKeyboard('?'),
                else => {},
            }
            return;
        }
        if (self.csi_private == '>' or self.csi_private == '<' or self.csi_private == '=') {
            if (final == 'u') self.handleKittyKeyboard(self.csi_private);
            return;
        }
        if (self.csi_private != 0) return;

        // The deferred wrap belongs to the cursor. A character written in the
        // last column leaves the cursor there with a wrap owed, and the next
        // character pays it by starting the row below. Only sequences that
        // move the cursor, or rewrite the line it is sitting on, cancel that
        // debt -- setting a colour does not.
        switch (final) {
            // Neither moves the cursor, so neither touches the wrap.
            'm', 's', 'n', 'c', 'b' => {},
            else => self.wrap_pending = false,
        }

        switch (final) {
            'A', 'k' => self.cursor_row -|= self.param(0, 1),
            'B', 'e' => self.cursor_row = @min(self.rows - 1, self.cursor_row +| self.param(0, 1)),
            'C', 'a' => self.cursor_col = @min(self.cols - 1, self.cursor_col +| self.param(0, 1)),
            'D', 'j' => self.cursor_col -|= self.param(0, 1),
            'E' => { // CNL
                self.cursor_col = 0;
                self.cursor_row = @min(self.rows - 1, self.cursor_row +| self.param(0, 1));
            },
            'F' => { // CPL
                self.cursor_col = 0;
                self.cursor_row -|= self.param(0, 1);
            },
            'G', '`' => self.cursor_col = @min(self.cols - 1, self.param(0, 1) - 1),
            'I' => self.forwardTab(self.param(0, 1)),
            'Z' => self.backTab(self.param(0, 1)),
            'd' => self.cursor_row = @min(self.rows - 1, self.param(0, 1) - 1),
            'H', 'f' => {
                self.cursor_row = @min(self.rows - 1, self.param(0, 1) - 1);
                self.cursor_col = @min(self.cols - 1, self.param(1, 1) - 1);
            },
            'J' => self.eraseInDisplay(self.paramRaw(0, 0)),
            'K' => self.eraseInLine(self.paramRaw(0, 0)),
            'L' => self.insertLines(self.param(0, 1)),
            'M' => self.deleteLines(self.param(0, 1)),
            'P' => self.deleteChars(self.param(0, 1)),
            'X' => self.eraseChars(self.param(0, 1)),
            '@' => self.insertChars(self.param(0, 1)),
            'b' => { // REP: repeat preceding graphic character (used by ncurses/terminfo)
                if (self.last_ch >= 0x20) {
                    const count = @min(self.param(0, 1), self.cols * self.rows);
                    for (0..count) |_| self.putChar(self.last_ch);
                }
            },
            'c' => { // DA1: Primary Device Attributes (VT220 + ANSI colour)
                if (self.paramRaw(0, 0) == 0) self.queueReply("\x1b[?62;22c");
            },
            'n' => switch (self.paramRaw(0, 0)) {
                5 => self.queueReply("\x1b[0n"), // DSR: terminal OK
                6 => { // CPR: Cursor Position Report (1-based)
                    var tmp: [32]u8 = undefined;
                    const s = std.mem.print(&tmp, "\x1b[{d};{d}R", .{
                        self.cursor_row + 1,
                        self.cursor_col + 1,
                    }) catch "";
                    self.queueReply(s);
                },
                else => {},
            },
            // Clamped to the height: scrolling a region by more lines than it
            // holds leaves it blank, and every further turn only pushes one
            // more blank line into the history. Taken literally, an absurd
            // parameter asked for four billion of them, and since this runs on
            // the thread that draws, the window simply stopped responding.
            'S' => for (0..@min(self.param(0, 1), self.rows)) |_| self.scrollUp(),
            'T' => for (0..@min(self.param(0, 1), self.rows)) |_| self.scrollDown(),
            'm' => self.applySgr(),
            'r' => {
                const top = self.param(0, 1) - 1;
                const bot = self.param(1, self.rows) - 1;
                if (top < bot and bot < self.rows) {
                    self.scroll_top = top;
                    self.scroll_bot = bot;
                    // Per VT100/xterm spec, DECSTBM homes the cursor to (0, 0).
                    self.cursor_row = 0;
                    self.cursor_col = 0;
                }
            },
            's' => self.saveCursor(),
            'u' => self.restoreCursor(),
            else => {},
        }
        self.dirty = true;
    }

    fn queueReply(self: *Terminal, bytes: []const u8) void {
        const room = self.reply_buf.len - self.reply_len;
        if (bytes.len > room) return;
        @memcpy(self.reply_buf[self.reply_len..][0..bytes.len], bytes);
        self.reply_len += bytes.len;
    }

    /// Drains any pending terminal-to-host response bytes (e.g. CPR `\x1b[row;colR`).
    pub fn takeReply(self: *Terminal, out: *[64]u8) []const u8 {
        const n = self.reply_len;
        if (n == 0) return out[0..0];
        @memcpy(out[0..n], self.reply_buf[0..n]);
        self.reply_len = 0;
        return out[0..n];
    }

    fn setPrivateMode(self: *Terminal, on: bool) void {
        for (self.params[0..self.param_count]) |mode| {
            switch (mode) {
                7 => self.auto_wrap = on, // DECAWM
                25 => self.cursor_visible = on, // DECTCEM
                1000 => self.mouse.buttons = on,
                1002 => self.mouse.drag = on,
                1003 => self.mouse.any_motion = on,
                1006 => self.mouse.sgr = on,
                2004 => self.bracketed_paste = on,
                2026 => self.sync_output = on, // Synchronized Output (agy, Ink, etc.)
                1049, 1047, 47 => if (on) self.enterAltScreen() else self.leaveAltScreen(),
                else => {},
            }
        }
        self.dirty = true;
    }

    /// Replies to DECRQM (`CSI ? Ps $ p`) with `CSI ? Ps ; Pm $ y`:
    /// 0 = not recognized, 1 = set, 2 = reset.
    fn replyPrivateMode(self: *Terminal, mode: u32) void {
        const state: ?bool = switch (mode) {
            7 => self.auto_wrap,
            25 => self.cursor_visible,
            1000 => self.mouse.buttons,
            1002 => self.mouse.drag,
            1003 => self.mouse.any_motion,
            1006 => self.mouse.sgr,
            1047, 1049, 47 => self.alt != null,
            2004 => self.bracketed_paste,
            2026 => self.sync_output,
            else => null,
        };
        const code: u8 = if (state) |on| (if (on) 1 else 2) else 0;
        var tmp: [32]u8 = undefined;
        const s = std.mem.print(&tmp, "\x1b[?{d};{d}$y", .{ mode, code }) catch return;
        self.queueReply(s);
    }

    fn saveCursor(self: *Terminal) void {
        self.saved = .{
            .row = self.cursor_row,
            .col = self.cursor_col,
            .fg = self.fg,
            .bg = self.bg,
            .attrs = self.attrs,
            .extra = self.extra,
            .auto_wrap = self.auto_wrap,
        };
    }

    fn restoreCursor(self: *Terminal) void {
        self.cursor_row = @min(self.saved.row, self.rows - 1);
        self.cursor_col = @min(self.saved.col, self.cols - 1);
        self.fg = self.saved.fg;
        self.bg = self.saved.bg;
        self.attrs = self.saved.attrs;
        self.extra = self.saved.extra;
        self.auto_wrap = self.saved.auto_wrap;
        self.wrap_pending = false;
    }

    fn internUnderlineColor(self: *Terminal, color: Color) u5 {
        if (color == .default) return 0;
        for (self.ul_colors[0..self.ul_color_len], 0..) |existing, slot_i| {
            if (existing.eql(color)) return @intCast(slot_i + 1);
        }
        if (self.ul_color_len < self.ul_colors.len) {
            const slot_i = self.ul_color_len;
            self.ul_colors[slot_i] = color;
            self.ul_color_len += 1;
            return @intCast(slot_i + 1);
        }
        const slot_i = self.ul_color_next;
        self.ul_colors[slot_i] = color;
        self.ul_color_next = @intCast((@as(usize, slot_i) + 1) % self.ul_colors.len);
        return @intCast(slot_i + 1);
    }

    /// Resolves a cell's underline colour (SGR 58) or falls back to `fg`.
    pub fn resolveUnderlineColor(self: *const Terminal, cell: Cell, th: *const theme.Theme, fallback_fg: u32) u32 {
        const slot = cell.extra.underline_color;
        if (slot == 0 or slot > self.ul_color_len) return fallback_fg;
        return resolveColor(self.ul_colors[slot - 1], th, fallback_fg);
    }

    fn skipSubparams(self: *const Terminal, i: *usize) void {
        while (i.* + 1 < self.param_count and self.param_sep[i.* + 1] == ':') {
            i.* += 1;
        }
    }

    fn applySgr(self: *Terminal) void {
        if (self.param_count == 0) {
            self.resetAttrs();
            return;
        }
        var i: usize = 0;
        while (i < self.param_count) : (i += 1) {
            switch (self.params[i]) {
                0 => self.resetAttrs(),
                1 => self.attrs.bold = true,
                2 => self.attrs.dim = true,
                3 => self.attrs.italic = true,
                4 => {
                    // `4` or `4:1..5` selects underline style; `4:0` turns it off.
                    if (i + 1 < self.param_count and self.param_sep[i + 1] == ':') {
                        const style: UnderlineStyle = switch (self.params[i + 1]) {
                            0 => .none,
                            1 => .single,
                            2 => .double,
                            3 => .curly,
                            4 => .dotted,
                            5 => .dashed,
                            else => .single,
                        };
                        self.extra.underline_style = style;
                        self.attrs.underline = style != .none;
                        self.skipSubparams(&i);
                    } else {
                        self.extra.underline_style = .single;
                        self.attrs.underline = true;
                    }
                },
                7 => self.attrs.inverse = true,
                8 => self.attrs.hidden = true,
                9 => self.attrs.strike = true,
                21, 22 => {
                    self.attrs.bold = false;
                    self.attrs.dim = false;
                },
                23 => self.attrs.italic = false,
                24 => {
                    self.attrs.underline = false;
                    self.extra.underline_style = .none;
                },
                27 => self.attrs.inverse = false,
                28 => self.attrs.hidden = false,
                29 => self.attrs.strike = false,
                30...37 => self.fg = .{ .indexed = @intCast(self.params[i] - 30) },
                38 => self.fg = self.extendedColor(&i) orelse self.fg,
                39 => self.fg = .default,
                40...47 => self.bg = .{ .indexed = @intCast(self.params[i] - 40) },
                48 => self.bg = self.extendedColor(&i) orelse self.bg,
                49 => self.bg = .default,
                58 => {
                    if (self.extendedColor(&i)) |c| {
                        self.extra.underline_color = self.internUnderlineColor(c);
                    }
                },
                59 => self.extra.underline_color = 0,
                90...97 => self.fg = .{ .indexed = @intCast(self.params[i] - 90 + 8) },
                100...107 => self.bg = .{ .indexed = @intCast(self.params[i] - 100 + 8) },
                else => self.skipSubparams(&i),
            }
        }
    }

    /// Consumes the tail of `38;…` / `38:…` / `48;…` / `48:…`, advancing `i`
    /// past what it uses. Handles both semicolon (`38;2;R;G;B`) and ITU T.416
    /// colon (`38:2::R:G:B`, `38:2:R:G:B`, `38:5:N`) forms.
    fn extendedColor(self: *const Terminal, i: *usize) ?Color {
        if (i.* + 1 >= self.param_count) return null;
        if (self.param_sep[i.* + 1] == ':') {
            const start = i.* + 1;
            var end = start;
            while (end + 1 < self.param_count and self.param_sep[end + 1] == ':') end += 1;
            const sub = self.params[start .. end + 1];
            i.* = end;
            if (sub.len >= 2 and sub[0] == 5) {
                return .{ .indexed = @intCast(@min(sub[1], 255)) };
            }
            if (sub.len >= 5 and sub[0] == 2) {
                // `38:2:<colorspace>:R:G:B`
                return .{ .rgb = .{
                    @intCast(@min(sub[2], 255)),
                    @intCast(@min(sub[3], 255)),
                    @intCast(@min(sub[4], 255)),
                } };
            }
            if (sub.len == 4 and sub[0] == 2) {
                // Short form `38:2:R:G:B`
                return .{ .rgb = .{
                    @intCast(@min(sub[1], 255)),
                    @intCast(@min(sub[2], 255)),
                    @intCast(@min(sub[3], 255)),
                } };
            }
            return null;
        }
        switch (self.params[i.* + 1]) {
            2 => { // 38;2;R;G;B
                if (i.* + 4 >= self.param_count) {
                    i.* = self.param_count;
                    return null;
                }
                const rgb = [3]u8{
                    @intCast(@min(self.params[i.* + 2], 255)),
                    @intCast(@min(self.params[i.* + 3], 255)),
                    @intCast(@min(self.params[i.* + 4], 255)),
                };
                i.* += 4;
                return .{ .rgb = rgb };
            },
            5 => { // 38;5;N
                if (i.* + 2 >= self.param_count) {
                    i.* = self.param_count;
                    return null;
                }
                const n: u8 = @intCast(@min(self.params[i.* + 2], 255));
                i.* += 2;
                return .{ .indexed = n };
            },
            else => {
                i.* += 1;
                return null;
            },
        }
    }

    fn feedOsc(self: *Terminal, byte: u8) void {
        if (byte == 0x07) { // BEL terminator
            self.finishOsc();
            self.state = .ground;
            return;
        }
        if (byte == 0x1B) { // ST is ESC \ ; the backslash is swallowed next
            self.finishOsc();
            self.state = .esc;
            return;
        }
        if (byte == 0x18 or byte == 0x1A) { // CAN / SUB abort the string
            self.osc_len = 0;
            self.osc52 = false;
            self.osc52_buf.clearAndFree(self.gpa);
            self.state = .ground;
            return;
        }
        if (self.osc52) {
            if (self.osc52_buf.items.len < MAX_CLIPBOARD)
                self.osc52_buf.append(self.gpa, byte) catch {};
            return;
        }
        if (self.osc_len < self.osc_buf.len) {
            self.osc_buf[self.osc_len] = byte;
            self.osc_len += 1;
        }
        if (self.osc_len == 3 and std.mem.eql(u8, self.osc_buf[0..3], "52;")) self.osc52 = true;
    }

    /// Handles OSC 0/1/2 (window title), 7 (working directory), 52 (clipboard)
    /// and 133 (FinalTerm / shell integration prompt marks).
    fn finishOsc(self: *Terminal) void {
        if (self.osc52) {
            self.osc52 = false;
            self.osc_len = 0;
            self.finishClipboard(self.osc52_buf.items);
            self.osc52_buf.clearAndFree(self.gpa);
            return;
        }
        const s = self.osc_buf[0..self.osc_len];
        self.osc_len = 0;
        const sep = std.mem.indexOfScalar(u8, s, ';') orelse return;
        const code = s[0..sep];
        const payload = s[sep + 1 ..];

        if (std.mem.eql(u8, code, "0") or
            std.mem.eql(u8, code, "1") or
            std.mem.eql(u8, code, "2"))
        {
            const n = @min(payload.len, MAX_TITLE);
            @memcpy(self.title[0..n], payload[0..n]);
            self.title_len = n;
            self.dirty = true;
            return;
        }
        if (std.mem.eql(u8, code, "7")) {
            self.parseOsc7(payload);
            return;
        }
        if (std.mem.eql(u8, code, "8")) {
            self.parseOsc8(payload);
            return;
        }
        if (std.mem.eql(u8, code, "133")) {
            if (payload.len == 0) return;
            switch (payload[0]) {
                'A' => self.recordPrompt(),
                'D' => self.command_done = true,
                else => {},
            }
            return;
        }
    }

    /// Parses an `OSC 7` working directory URL (`file://host/path`) into `cwd`
    /// with percent-decoding and zero heap allocations.
    fn parseOsc7(self: *Terminal, url: []const u8) void {
        const prefix = "file://";
        if (!std.mem.startsWith(u8, url, prefix)) return;
        const rest = url[prefix.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return;
        const encoded = rest[slash..];
        if (encoded.len == 0) return;

        var out_len: usize = 0;
        var i: usize = 0;
        while (i < encoded.len and out_len < MAX_CWD) {
            if (encoded[i] == '%' and i + 2 < encoded.len) {
                if (hexVal(encoded[i + 1])) |hi| {
                    if (hexVal(encoded[i + 2])) |lo| {
                        self.cwd[out_len] = (hi << 4) | lo;
                        out_len += 1;
                        i += 3;
                        continue;
                    }
                }
            }
            self.cwd[out_len] = encoded[i];
            out_len += 1;
            i += 1;
        }
        self.cwd_len = out_len;
    }

    /// Parses `OSC 8;params;uri` hyperlinks into the lazily allocated ring pool.
    fn parseOsc8(self: *Terminal, payload: []const u8) void {
        const sep = std.mem.indexOfScalar(u8, payload, ';') orelse return;
        const uri = payload[sep + 1 ..];
        if (uri.len == 0) {
            self.active_link = 0;
            return;
        }
        // Only allow safe web/file/mail schemes.
        const scheme_end = std.mem.indexOfScalar(u8, uri, ':') orelse return;
        const scheme = uri[0..scheme_end];
        const allowed = [_][]const u8{ "http", "https", "ftp", "file", "mailto" };
        for (allowed) |a| {
            if (std.ascii.eqlIgnoreCase(scheme, a)) break;
        } else return;

        if (self.links == null) {
            const lp = self.gpa.create(LinkPool) catch return;
            lp.* = .{};
            self.links = lp;
        }
        self.active_link = self.links.?.intern(uri);
    }

    fn hexVal(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }

    /// `<selection>;<base64>` after the `52;`. A `?` asks to read the
    /// clipboard back, which is refused: anything on a remote host could
    /// then quietly read whatever was copied here.
    fn finishClipboard(self: *Terminal, s: []const u8) void {
        const sep = std.mem.indexOfScalar(u8, s, ';') orelse return;
        const data = s[sep + 1 ..];
        if (std.mem.eql(u8, data, "?")) return;
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(data) catch return;
        const out = self.gpa.allocSentinel(u8, n, 0) catch return;
        dec.decode(out, data) catch {
            self.gpa.free(out);
            return;
        };
        if (self.clipboard) |old| self.gpa.free(old);
        self.clipboard = out;
    }

    /// Hands over text copied with OSC 52, if any. The caller frees it.
    pub fn takeClipboard(self: *Terminal) ?[:0]u8 {
        defer self.clipboard = null;
        return self.clipboard;
    }

    fn feedString(self: *Terminal, byte: u8) void {
        if (byte == 0x07) {
            self.state = .ground;
        } else if (byte == 0x1B) {
            self.state = .esc;
        }
    }
};

/// Which mouse events a program asked for, and in which encoding.
///
/// A program that has asked wants to handle the mouse itself -- `less` scrolls
/// with the wheel, `vim` moves the cursor on a click -- so the terminal must
/// forward events rather than act on them.
pub const MouseMode = struct {
    /// DECSET 1000: button presses and releases.
    buttons: bool = false,
    /// DECSET 1002: also movement while a button is held.
    drag: bool = false,
    /// DECSET 1003: also movement with no button held.
    any_motion: bool = false,
    /// DECSET 1006: the SGR encoding, which has no 223-column limit.
    sgr: bool = false,

    pub fn wants(self: MouseMode) bool {
        return self.buttons or self.drag or self.any_motion;
    }

    /// Whether the program wants to hear about the pointer moving.
    ///
    /// 1000 asks only for presses and releases; 1002 adds movement while a
    /// button is down; 1003 adds all of it. Asked separately from `wants`
    /// because a program on 1000 alone must not be sent a report for every
    /// cell the pointer crosses.
    pub fn wantsMotion(self: MouseMode, button_held: bool) bool {
        if (self.any_motion) return true;
        return self.drag and button_held;
    }

    /// The button code for a motion report: the protocol's motion bit added to
    /// the button being held, or to the same 3 a release uses when none is.
    pub fn motionCode(held: ?u8) u8 {
        return 32 + (held orelse 3);
    }

    /// Encodes one event for the program.
    ///
    /// `button` is the code the protocol uses: 0-2 for the buttons, 64 and 65
    /// for the wheel; `row` and `col` are zero-based here and one-based on the
    /// wire. Returns the bytes written into `buf`.
    pub fn encode(
        self: MouseMode,
        buf: []u8,
        button: u8,
        col: u32,
        row: u32,
        pressed: bool,
    ) []const u8 {
        if (self.sgr) {
            return std.mem.print(buf, "\x1b[<{d};{d};{d}{c}", .{
                button,
                col + 1,
                row + 1,
                @as(u8, if (pressed) 'M' else 'm'),
            }) catch buf[0..0];
        }

        // The original encoding adds 32 to every field so each lands in a
        // printable byte, which also caps it at column 223.
        if (col > 222 or row > 222) return buf[0..0];
        if (buf.len < 6) return buf[0..0];
        const code: u8 = if (pressed) button else 3;
        buf[0] = 0x1b;
        buf[1] = '[';
        buf[2] = 'M';
        buf[3] = 32 + code;
        buf[4] = @intCast(32 + col + 1);
        buf[5] = @intCast(32 + row + 1);
        return buf[0..6];
    }
};

/// A range of the buffer, as the mouse drew it.
///
/// Anchored where the drag began and headed where it is now, so dragging
/// backwards selects the same span as dragging forwards.
pub const Selection = struct {
    anchor_row: u32,
    anchor_col: u32,
    head_row: u32,
    head_col: u32,
    /// Set once the pointer has moved; a click alone selects nothing.
    active: bool = false,
    /// Rectangular (block) selection started with Alt+drag.
    rect: bool = false,

    const Point = struct { row: u32, col: u32 };

    fn ordered(self: Selection) struct { start: Point, end: Point } {
        const a = Point{ .row = self.anchor_row, .col = self.anchor_col };
        const b = Point{ .row = self.head_row, .col = self.head_col };
        const a_first = a.row < b.row or (a.row == b.row and a.col <= b.col);
        return if (a_first) .{ .start = a, .end = b } else .{ .start = b, .end = a };
    }

    /// Whether a cell falls inside the selection. `row` is absolute, as the
    /// selection's own rows are -- `Terminal.absRow` converts. The end column
    /// is exclusive, so a drag that has not left its cell selects nothing.
    pub fn contains(self: Selection, row: u32, col: u32) bool {
        if (!self.active) return false;
        if (self.rect) {
            const r0 = @min(self.anchor_row, self.head_row);
            const r1 = @max(self.anchor_row, self.head_row);
            const c0 = @min(self.anchor_col, self.head_col);
            const c1 = @max(self.anchor_col, self.head_col);
            return row >= r0 and row <= r1 and col >= c0 and col < c1;
        }
        const r = self.ordered();
        if (row < r.start.row or row > r.end.row) return false;
        if (row == r.start.row and col < r.start.col) return false;
        if (row == r.end.row and col >= r.end.col) return false;
        return true;
    }

    pub fn isEmpty(self: Selection) bool {
        if (!self.active) return true;
        if (self.rect) return self.anchor_col == self.head_col;
        const r = self.ordered();
        return r.start.row == r.end.row and r.start.col == r.end.col;
    }
};

fn isWordChar(cp: u21) bool {
    if (cp >= 128) return true;
    const b: u8 = @intCast(cp);
    return std.ascii.isAlphanumeric(b) or switch (b) {
        '_', '-', '.', '~', '/', ':', '@', '#', '%' => true,
        else => false,
    };
}

/// Selects the word (or whitespace run) under `(abs_row, col)` on double-click.
pub fn wordSelection(t: *const Terminal, abs_row: u32, col: u32) Selection {
    if (abs_row >= t.absRows() or t.cols == 0) {
        return .{ .anchor_row = abs_row, .anchor_col = 0, .head_row = abs_row, .head_col = 0 };
    }
    const cells = t.srcRow(abs_row);
    var c = @min(col, t.cols - 1);
    if (cells[c].ch == 0 and c > 0) c -= 1;
    const ch = cells[c].ch;
    const cls: u2 = if (ch == ' ' or ch == 0) 0 else if (isWordChar(ch)) 1 else 2;

    var start = c;
    while (start > 0) {
        const prev = cells[start - 1].ch;
        if (prev == 0) {
            if (start >= 2) {
                const lead = cells[start - 2].ch;
                const pcls: u2 = if (lead == ' ' or lead == 0) 0 else if (isWordChar(lead)) 1 else 2;
                if (pcls != cls) break;
                start -= 2;
                continue;
            }
            break;
        }
        const pcls: u2 = if (prev == ' ') 0 else if (isWordChar(prev)) 1 else 2;
        if (pcls != cls) break;
        start -= 1;
    }

    var end = c + 1;
    if (end < t.cols and cells[end].ch == 0) end += 1;
    while (end < t.cols) {
        const cur = cells[end].ch;
        if (cur == 0) {
            end += 1;
            continue;
        }
        const ccls: u2 = if (cur == ' ') 0 else if (isWordChar(cur)) 1 else 2;
        if (ccls != cls) break;
        end += 1;
        if (end < t.cols and cells[end].ch == 0) end += 1;
    }
    return .{
        .anchor_row = abs_row,
        .anchor_col = start,
        .head_row = abs_row,
        .head_col = end,
        .active = true,
    };
}

/// Selects the entire logical line (following soft wraps) on triple-click.
pub fn lineSelection(t: *const Terminal, abs_row: u32) Selection {
    if (t.absRows() == 0 or t.cols == 0) {
        return .{ .anchor_row = 0, .anchor_col = 0, .head_row = 0, .head_col = 0 };
    }
    var start = @min(abs_row, t.absRows() - 1);
    while (start > 0 and t.srcWrapped(start - 1)) start -= 1;
    var end = @min(abs_row, t.absRows() - 1);
    while (end + 1 < t.absRows() and t.srcWrapped(end)) end += 1;
    return .{
        .anchor_row = start,
        .anchor_col = 0,
        .head_row = end,
        .head_col = t.cols,
        .active = true,
    };
}

/// Writes the selected text into `buf`, as UTF-8.
///
/// Trailing blanks are dropped from every line but the last, because a
/// terminal pads its rows with spaces and pasting them back is never wanted.
pub fn selectedText(t: *const Terminal, sel: Selection, buf: []u8) []const u8 {
    if (sel.isEmpty()) return buf[0..0];
    var n: usize = 0;

    if (sel.rect) {
        const r0 = @min(sel.anchor_row, sel.head_row);
        const r1 = @max(sel.anchor_row, sel.head_row);
        const c0 = @min(sel.anchor_col, sel.head_col);
        const c1 = @min(@max(sel.anchor_col, sel.head_col), t.cols);
        var row = r0;
        while (row <= r1 and row < t.absRows()) : (row += 1) {
            const cells = t.srcRow(row);
            const line_start = n;
            var col = c0;
            while (col < c1) : (col += 1) {
                const cp = cells[col].ch;
                if (cp == 0) continue;
                const len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
                if (n + len > buf.len) return buf[0..n];
                n += std.unicode.utf8Encode(cp, buf[n..]) catch break;
            }
            while (n > line_start and buf[n - 1] == ' ') n -= 1;
            if (row != r1) {
                if (n == buf.len) return buf[0..n];
                buf[n] = '\n';
                n += 1;
            }
        }
        return buf[0..n];
    }

    const r = sel.ordered();
    var row = r.start.row;
    while (row <= r.end.row and row < t.absRows()) : (row += 1) {
        const cells = t.srcRow(row);
        const from = if (row == r.start.row) r.start.col else 0;
        const to = if (row == r.end.row) @min(r.end.col, t.cols) else t.cols;

        var line_start = n;
        var col = from;
        while (col < to) : (col += 1) {
            const cp = cells[col].ch;
            // Skip continuation spacer cells belonging to a double-width character.
            if (cp == 0) continue;
            const len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
            if (n + len > buf.len) return buf[0..n];
            n += std.unicode.utf8Encode(cp, buf[n..]) catch break;
        }
        const soft_wrapped = row != r.end.row and to == t.cols and t.srcWrapped(row);
        if (!soft_wrapped) {
            while (n > line_start and buf[n - 1] == ' ') n -= 1;
            line_start = n;
        }

        if (row != r.end.row and !soft_wrapped) {
            if (n == buf.len) return buf[0..n];
            buf[n] = '\n';
            n += 1;
        }
    }
    return buf[0..n];
}

/// The URL under absolute row `row`, column `col`, if the cell is part of one.
///
/// Prefers explicit OSC 8 hyperlinks, then falls back to plain-text URLs
/// followed across wraps.
pub fn urlAt(t: *const Terminal, row: u32, col: u32, buf: []u8) ?[]const u8 {
    if (row >= t.absRows() or col >= t.cols) return null;
    const clicked = t.srcRow(row)[col];
    if (clicked.link_id != 0) {
        if (t.linkUrl(clicked.link_id)) |uri| {
            const copy_len = @min(uri.len, buf.len);
            @memcpy(buf[0..copy_len], uri[0..copy_len]);
            return buf[0..copy_len];
        }
    }
    var start = row;
    while (start > 0 and joinsNext(t, start - 1)) start -= 1;
    var end = row + 1;
    while (end < t.absRows() and joinsNext(t, end - 1)) end += 1;
    const span = end - start;

    // URLs are ASCII; anything else is treated as a break between words.
    var n: usize = 0;
    var r = start;
    fill: while (r < start + span) : (r += 1) {
        for (t.srcRow(r)) |c| {
            if (n == buf.len) break :fill;
            buf[n] = if (c.ch > ' ' and c.ch < 0x7f) @intCast(c.ch) else ' ';
            n += 1;
        }
    }
    const at = @as(usize, row - start) * t.cols + col;
    if (at >= n or buf[at] == ' ') return null;

    var lo = at;
    while (lo > 0 and buf[lo - 1] != ' ') lo -= 1;
    var hi = at;
    while (hi < n and buf[hi] != ' ') hi += 1;

    const word = buf[lo..hi];
    const sep = std.mem.indexOf(u8, word, "://") orelse return null;
    var b = sep;
    while (b > 0 and std.ascii.isAlphabetic(word[b - 1])) b -= 1;
    const scheme = word[b..sep];
    const allowed = [_][]const u8{ "http", "https", "ftp", "file" };
    for (allowed) |a| {
        if (std.ascii.eqlIgnoreCase(scheme, a)) break;
    } else return null;

    var url = word[b..];
    // Sentence punctuation and a closing bracket the URL never opened belong
    // to the text around it, as in "(see https://x.y/z)."
    while (url.len > 0) {
        const last = url[url.len - 1];
        const strip = switch (last) {
            '.', ',', ';', ':', '!', '?', '\'', '"' => true,
            ')' => std.mem.count(u8, url, "(") < std.mem.count(u8, url, ")"),
            ']' => std.mem.count(u8, url, "[") < std.mem.count(u8, url, "]"),
            '>' => true,
            else => false,
        };
        if (!strip) break;
        url = url[0 .. url.len - 1];
    }
    const url_lo = lo + b;
    if (at < url_lo or at >= url_lo + url.len or url.len <= scheme.len + 3) return null;
    return url;
}

/// Whether row `r` runs on into the next one: wrapped by the terminal, or
/// text that fills it to the last column with more starting the next row.
fn joinsNext(t: *const Terminal, r: u32) bool {
    if (t.srcWrapped(r)) return true;
    if (r + 1 >= t.absRows()) return false;
    const isText = struct {
        fn f(c: Cell) bool {
            return c.ch > ' ' and c.ch < 0x7f;
        }
    }.f;
    return isText(t.srcRow(r)[t.cols - 1]) and isText(t.srcRow(r + 1)[0]);
}

/// An upper bound for the UTF-8 bytes `selectedText` can write. Each terminal
/// cell is one Unicode code point (at most four bytes), plus one line break per
/// selected row. The bound lets callers allocate once without truncating.
pub fn selectedTextCapacity(t: *const Terminal, sel: Selection) usize {
    if (sel.isEmpty()) return 0;
    const r = sel.ordered();
    if (r.start.row >= t.absRows()) return 0;
    const last = @min(r.end.row, t.absRows() - 1);
    const rows = @as(usize, last - r.start.row) + 1;
    return rows * (@as(usize, t.cols) * 4 + 1);
}

// -- tests -----------------------------------------------------------------

const testing = std.testing;

fn testTerm(cols: u32, rows: u32) !Terminal {
    return Terminal.init(testing.allocator, cols, rows, 8);
}

/// The text of one row, trailing blanks trimmed.
fn rowText(t: *const Terminal, row: u32, buf: []u8) []const u8 {
    var n: usize = 0;
    for (0..t.cols) |c| {
        const cp = t.cellAt(row, @intCast(c)).ch;
        if (cp == 0) continue;
        n += std.unicode.utf8Encode(cp, buf[n..]) catch 0;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

/// The text of an arbitrary row slice, trailing blanks trimmed.
fn sliceText(row: []const Cell, buf: []u8) []const u8 {
    var n: usize = 0;
    for (row) |cell| {
        if (cell.ch == 0) continue;
        n += std.unicode.utf8Encode(cell.ch, buf[n..]) catch 0;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

test "a Cell stays small enough for a long history" {
    // The scrollback multiplies this by every stored row, so a regression here
    // costs megabytes per tab.
    try testing.expect(@sizeOf(Cell) <= 16);
    try testing.expect(@sizeOf(Color) <= 4);
}

test "a tab that never scrolls allocates no history" {
    var t = try testTerm(80, 24);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.sb.len);
    try testing.expectEqual(@as(u32, 0), t.sb_rows);

    // Writing without overflowing the screen must not reserve anything.
    t.write("hello\r\nworld");
    try testing.expectEqual(@as(usize, 0), t.sb.len);
}

test "history grows on demand and stops at the cap" {
    var t = try Terminal.init(testing.allocator, 4, 1, 300);
    defer t.deinit();
    for (0..40) |_| t.write("x\r\n");
    try testing.expect(t.sb_rows > 0);
    try testing.expect(t.sb_rows <= 300);
    const grown_once = t.sb_rows;

    for (0..400) |_| t.write("y\r\n");
    try testing.expectEqual(@as(u32, 300), t.sb_rows);
    try testing.expectEqual(@as(u32, 300), t.sb_len);
    try testing.expect(t.sb_rows > grown_once);
}

test "growing the history keeps the rows in order" {
    var t = try Terminal.init(testing.allocator, 4, 1, 400);
    defer t.deinit();
    // Enough lines to cross at least one growth step.
    for (0..200) |i| {
        var buf: [8]u8 = undefined;
        t.write(std.mem.print(&buf, "{d}\r\n", .{i % 10}) catch unreachable);
    }
    // The most recent scrolled-off row must be the one written just before it.
    const last = t.scrollbackRow(1).?;
    const prev = t.scrollbackRow(2).?;
    try testing.expectEqual(@as(u21, '9'), last[0].ch);
    try testing.expectEqual(@as(u21, '8'), prev[0].ch);
}

test "a tab tailing a log stops growing at its memory budget" {
    // The row cap alone does not bound this: on a wide window each row is
    // expensive, and the tab would hold tens of megabytes for the session.
    var t = try Terminal.init(testing.allocator, 200, 4, 100_000);
    defer t.deinit();
    t.memory_budget = 1 << 20;

    for (0..40_000) |_| t.write("x\r\n");

    try testing.expect(t.historyBytes() <= t.memory_budget);
    try testing.expect(t.sb_rows <= t.maxHistoryRows());
    // The recent output is what survives, and it is still there.
    try testing.expect(t.sb_len > 0);
    try testing.expectEqual(@as(u21, 'x'), t.scrollbackRow(1).?[0].ch);
}

test "widening the window shrinks the history back inside the budget" {
    var t = try Terminal.init(testing.allocator, 40, 4, 100_000);
    defer t.deinit();
    t.memory_budget = 512 * 1024;
    for (0..20_000) |_| t.write("x\r\n");
    const rows_before = t.sb_rows;
    try testing.expect(rows_before > 0);
    try testing.expect(t.historyBytes() <= t.memory_budget);

    // Ten times the width: every stored row now costs ten times as much, so
    // the rows that fitted before no longer do.
    try t.resize(400, 4);
    try testing.expect(t.historyBytes() <= t.memory_budget);
    try testing.expect(t.sb_rows < rows_before);
    try testing.expect(t.compactions > 0);
    // What survives is the recent end of the history.
    try testing.expect(t.sb_len > 0);
    try testing.expectEqual(@as(u21, 'x'), t.scrollbackRow(1).?[0].ch);
}

test "the budget never squeezes the history below a usable size" {
    var t = try Terminal.init(testing.allocator, 500, 4, 5000);
    defer t.deinit();
    t.memory_budget = 1024; // absurdly small
    try testing.expect(t.maxHistoryRows() >= 64);
}

test "compaction keeps the newest rows, in order" {
    var t = try Terminal.init(testing.allocator, 4, 1, 4096);
    defer t.deinit();
    t.memory_budget = 4096 * 4 * @sizeOf(Cell) / 4; // forces a shrink below
    for (0..600) |i| {
        var buf: [8]u8 = undefined;
        t.write(std.mem.print(&buf, "{d}\r\n", .{i % 10}) catch unreachable);
    }
    const before = t.sb_len;
    const newest = t.scrollbackRow(1).?[0].ch;
    const second = t.scrollbackRow(2).?[0].ch;

    t.memory_budget = 64 * 4 * @sizeOf(Cell);
    t.compactHistory();

    try testing.expectEqual(@as(u32, 1), t.compactions);
    try testing.expect(t.sb_len < before);
    try testing.expect(t.sb_len > 0);
    // The most recent rows are untouched and still in order.
    try testing.expectEqual(newest, t.scrollbackRow(1).?[0].ch);
    try testing.expectEqual(second, t.scrollbackRow(2).?[0].ch);
}

test "compaction leaves a history that fits alone" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("a\r\nb\r\nc");
    const rows = t.sb_rows;
    t.compactHistory();
    try testing.expectEqual(rows, t.sb_rows);
    try testing.expectEqual(@as(u32, 0), t.compactions);
}

test "writing continues correctly after a compaction" {
    var t = try Terminal.init(testing.allocator, 4, 1, 4096);
    defer t.deinit();
    for (0..600) |_| t.write("a\r\n");
    t.memory_budget = 64 * 4 * @sizeOf(Cell);
    t.compactHistory();
    for (0..50) |_| t.write("b\r\n");
    try testing.expectEqual(@as(u21, 'b'), t.scrollbackRow(1).?[0].ch);
    try testing.expect(t.sb_len <= t.sb_rows);
    try testing.expect(t.sb_head < t.sb_rows);
}

test "a scrolled-back view survives a compaction" {
    var t = try Terminal.init(testing.allocator, 4, 1, 4096);
    defer t.deinit();
    for (0..600) |_| t.write("a\r\n");
    t.scrollView(400);
    t.memory_budget = 64 * 4 * @sizeOf(Cell);
    t.compactHistory();
    try testing.expect(t.view_offset <= t.sb_len);
    // The viewport still resolves to real rows rather than reading past the end.
    for (0..t.rows) |r| _ = t.viewRow(@intCast(r));
}

test "history still grows on demand after a resize" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc");
    try t.resize(9, 2);
    // Re-wrapping sizes the ring to what it actually holds; it has to be able
    // to grow again from there.
    const before = t.sb_len;
    try testing.expectEqual(t.sb_rows, before);
    t.write("\r\nddd\r\neee");
    // The history kept what it had and went on taking more: the newest row is
    // from after the resize, the oldest from before it.
    try testing.expect(t.sb_len > before);
    try testing.expectEqual(@as(u21, 'c'), t.scrollbackRow(1).?[0].ch);
    try testing.expectEqual(@as(u21, 'a'), t.scrollbackRow(t.sb_len).?[0].ch);
}

test "a selection covers the cells between its ends" {
    const sel = Selection{ .anchor_row = 1, .anchor_col = 2, .head_row = 1, .head_col = 5, .active = true };
    try testing.expect(!sel.contains(1, 1));
    try testing.expect(sel.contains(1, 2));
    try testing.expect(sel.contains(1, 4));
    try testing.expect(!sel.contains(1, 5)); // the end column is exclusive
    try testing.expect(!sel.contains(0, 3));
    try testing.expect(!sel.contains(2, 3));
}

test "dragging backwards selects the same span" {
    const forward = Selection{ .anchor_row = 0, .anchor_col = 1, .head_row = 2, .head_col = 4, .active = true };
    const backward = Selection{ .anchor_row = 2, .anchor_col = 4, .head_row = 0, .head_col = 1, .active = true };
    for (0..4) |row| {
        for (0..8) |col| {
            try testing.expectEqual(
                forward.contains(@intCast(row), @intCast(col)),
                backward.contains(@intCast(row), @intCast(col)),
            );
        }
    }
}

test "a selection spanning rows takes whole lines in the middle" {
    const sel = Selection{ .anchor_row = 0, .anchor_col = 3, .head_row = 2, .head_col = 2, .active = true };
    try testing.expect(!sel.contains(0, 2));
    try testing.expect(sel.contains(0, 3));
    try testing.expect(sel.contains(1, 0)); // middle row, start
    try testing.expect(sel.contains(1, 99)); // middle row, end
    try testing.expect(sel.contains(2, 1));
    try testing.expect(!sel.contains(2, 2));
}

test "a click that never moved selects nothing" {
    const idle = Selection{ .anchor_row = 1, .anchor_col = 1, .head_row = 1, .head_col = 1 };
    try testing.expect(idle.isEmpty());
    try testing.expect(!idle.contains(1, 1));

    const clicked = Selection{ .anchor_row = 1, .anchor_col = 1, .head_row = 1, .head_col = 1, .active = true };
    try testing.expect(clicked.isEmpty());
}

test "selected text comes back as it reads on screen" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("hello world\r\nsecond line\r\nthird");

    var buf: [128]u8 = undefined;
    const one_row = Selection{ .anchor_row = 0, .anchor_col = 6, .head_row = 0, .head_col = 11, .active = true };
    try testing.expectEqualStrings("world", selectedText(&t, one_row, &buf));

    const across = Selection{ .anchor_row = 0, .anchor_col = 6, .head_row = 1, .head_col = 6, .active = true };
    try testing.expectEqualStrings("world\nsecond", selectedText(&t, across, &buf));
}

test "the padding a terminal writes is not copied with the text" {
    // Rows are space-filled to the width; pasting that back is never wanted.
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("ab\r\ncd");

    var buf: [128]u8 = undefined;
    const sel = Selection{ .anchor_row = 0, .anchor_col = 0, .head_row = 1, .head_col = 20, .active = true };
    try testing.expectEqualStrings("ab\ncd", selectedText(&t, sel, &buf));
}

test "selected text handles multi-byte characters" {
    var t = try testTerm(20, 2);
    defer t.deinit();
    t.write("Привет мир");

    var buf: [128]u8 = undefined;
    const sel = Selection{ .anchor_row = 0, .anchor_col = 0, .head_row = 0, .head_col = 6, .active = true };
    try testing.expectEqualStrings("Привет", selectedText(&t, sel, &buf));
}

test "an empty selection yields no text" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("abc");
    var buf: [64]u8 = undefined;
    const empty = Selection{ .anchor_row = 0, .anchor_col = 1, .head_row = 0, .head_col = 1, .active = true };
    try testing.expectEqualStrings("", selectedText(&t, empty, &buf));
}

test "copying never runs past the buffer it was given" {
    var t = try testTerm(40, 6);
    defer t.deinit();
    for (0..6) |_| t.write("0123456789012345678901234567890123456789");

    var small: [10]u8 = undefined;
    const all = Selection{ .anchor_row = 0, .anchor_col = 0, .head_row = 5, .head_col = 40, .active = true };
    const out = selectedText(&t, all, &small);
    try testing.expect(out.len <= small.len);
}

test "selection capacity permits copying more than 64 KiB" {
    var t = try testTerm(256, 300);
    defer t.deinit();
    for (t.cells) |*cell| cell.ch = 'x';

    const sel = Selection{
        .anchor_row = 0,
        .anchor_col = 0,
        .head_row = t.rows - 1,
        .head_col = t.cols,
        .active = true,
    };
    const capacity = selectedTextCapacity(&t, sel);
    const buf = try testing.allocator.alloc(u8, capacity);
    defer testing.allocator.free(buf);
    const text = selectedText(&t, sel, buf);
    try testing.expect(text.len > 64 * 1024);
}

test "selection reads the scrolled-back view, not the live screen" {
    var t = try testTerm(6, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");
    t.scrollView(2);

    var buf: [64]u8 = undefined;
    const sel = Selection{ .anchor_row = 0, .anchor_col = 0, .head_row = 0, .head_col = 3, .active = true };
    try testing.expectEqualStrings("aaa", selectedText(&t, sel, &buf));
}

test "init clears the grid and sets a full-screen scroll region" {
    var t = try testTerm(80, 24);
    defer t.deinit();
    try testing.expectEqual(@as(u32, 80), t.cols);
    try testing.expectEqual(@as(u32, 24), t.rows);
    try testing.expectEqual(@as(usize, 80 * 24), t.cells.len);
    try testing.expectEqual(@as(u32, 0), t.scroll_top);
    try testing.expectEqual(@as(u32, 23), t.scroll_bot);
    for (t.cells) |c| try testing.expectEqual(@as(u21, ' '), c.ch);
}

test "init clamps a zero-sized grid to one cell" {
    var t = try Terminal.init(testing.allocator, 0, 0, 0);
    defer t.deinit();
    try testing.expectEqual(@as(u32, 1), t.cols);
    try testing.expectEqual(@as(u32, 1), t.rows);
}

test "printable text lands on the grid" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("Hello");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Hello", rowText(&t, 0, &buf));
    try testing.expectEqual(@as(u32, 5), t.cursor_col);
}

test "carriage return, newline and backspace move the cursor" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("AB\r\nC");
    try testing.expectEqual(@as(u32, 1), t.cursor_row);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("AB", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("C", rowText(&t, 1, &buf));

    t.write("\x08X");
    try testing.expectEqualStrings("X", rowText(&t, 1, &buf));
}

test "backspace stops at the left margin" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("\x08\x08\x08");
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
}

test "tab advances to the next eight-column stop and clamps at the edge" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("A\t");
    try testing.expectEqual(@as(u32, 8), t.cursor_col);
    t.write("\t");
    try testing.expectEqual(@as(u32, 16), t.cursor_col);
    t.write("\t");
    try testing.expectEqual(@as(u32, 19), t.cursor_col);
}

test "the last column holds a glyph before wrapping" {
    // A character printed in the final column must stay there; the wrap only
    // takes effect when the next character arrives.
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("ABCD");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u21, 'D'), t.cellAt(0, 3).ch);
    try testing.expect(t.wrap_pending);

    t.write("E");
    try testing.expectEqual(@as(u32, 1), t.cursor_row);
    try testing.expectEqual(@as(u21, 'E'), t.cellAt(1, 0).ch);
}

test "a carriage return cancels a pending wrap" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("ABCD\rX");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u21, 'X'), t.cellAt(0, 0).ch);
}

test "content scrolls up when the bottom row overflows" {
    var t = try testTerm(5, 3);
    defer t.deinit();
    t.write("one\r\ntwo\r\nthree\r\nfour");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("two", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("three", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("four", rowText(&t, 2, &buf));
}

test "scrolled-off rows are kept in scrollback" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");
    try testing.expectEqual(@as(u32, 2), t.sb_len);

    var buf: [64]u8 = undefined;
    const one_back = t.scrollbackRow(1).?;
    var n: usize = 0;
    for (one_back) |c| n += std.unicode.utf8Encode(c.ch, buf[n..]) catch 0;
    try testing.expectEqualStrings("bbb", std.mem.trimEnd(u8, buf[0..n], " "));
    try testing.expect(t.scrollbackRow(3) == null);
}

test "scrollback ring overwrites the oldest rows" {
    var t = try Terminal.init(testing.allocator, 4, 1, 2);
    defer t.deinit();
    t.write("a\r\nb\r\nc\r\nd\r\ne");
    try testing.expectEqual(@as(u32, 2), t.sb_len);
    try testing.expectEqual(@as(u21, 'd'), t.scrollbackRow(1).?[0].ch);
    try testing.expectEqual(@as(u21, 'c'), t.scrollbackRow(2).?[0].ch);
}

test "scrollView clamps to the available history" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");
    t.scrollView(-10);
    try testing.expectEqual(@as(u32, 0), t.view_offset);
    t.scrollView(10);
    try testing.expectEqual(t.sb_len, t.view_offset);

    // The viewport now shows history at the top.
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    for (t.viewRow(0)) |c| n += std.unicode.utf8Encode(c.ch, buf[n..]) catch 0;
    try testing.expectEqualStrings("aaa", std.mem.trimEnd(u8, buf[0..n], " "));

    t.scrollToBottom();
    try testing.expectEqual(@as(u32, 0), t.view_offset);
}

test "cursor movement sequences" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    t.cursor_row = 5;
    t.cursor_col = 10;
    t.write("\x1b[2A");
    try testing.expectEqual(@as(u32, 3), t.cursor_row);
    t.write("\x1b[3B");
    try testing.expectEqual(@as(u32, 6), t.cursor_row);
    t.write("\x1b[4C");
    try testing.expectEqual(@as(u32, 14), t.cursor_col);
    t.write("\x1b[5D");
    try testing.expectEqual(@as(u32, 9), t.cursor_col);
    // No parameter means one.
    t.write("\x1b[A");
    try testing.expectEqual(@as(u32, 5), t.cursor_row);
}

test "cursor movement saturates at the edges instead of wrapping" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    t.write("\x1b[99A\x1b[99D");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
    t.write("\x1b[99B\x1b[99C");
    try testing.expectEqual(@as(u32, 9), t.cursor_row);
    try testing.expectEqual(@as(u32, 19), t.cursor_col);
}

test "absolute positioning is one-based and clamped" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    t.write("\x1b[3;7H");
    try testing.expectEqual(@as(u32, 2), t.cursor_row);
    try testing.expectEqual(@as(u32, 6), t.cursor_col);
    t.write("\x1b[H");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
    t.write("\x1b[999;999H");
    try testing.expectEqual(@as(u32, 9), t.cursor_row);
    try testing.expectEqual(@as(u32, 19), t.cursor_col);
}

test "erase in display clears the whole screen, not just one line" {
    // The original implementation aliased ED onto EL, so rows below the cursor
    // survived a `clear`.
    var t = try testTerm(5, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc");
    t.write("\x1b[2;2H\x1b[0J");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("aaa", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("b", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("", rowText(&t, 2, &buf));
}

test "erase in display mode 1 clears up to and including the cursor" {
    var t = try testTerm(5, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc");
    t.write("\x1b[2;2H\x1b[1J");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("  b", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("ccc", rowText(&t, 2, &buf));
}

test "erase in display mode 2 clears everything" {
    var t = try testTerm(5, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\x1b[2J");
    for (t.cells) |c| try testing.expectEqual(@as(u21, ' '), c.ch);
}

test "erase in line respects its three modes" {
    var t = try testTerm(6, 2);
    defer t.deinit();
    var buf: [64]u8 = undefined;

    t.write("abcdef\x1b[1;4H\x1b[0K");
    try testing.expectEqualStrings("abc", rowText(&t, 0, &buf));

    t.write("\x1b[2J\x1b[1;1Habcdef\x1b[1;4H\x1b[1K");
    try testing.expectEqualStrings("    ef", rowText(&t, 0, &buf));

    t.write("\x1b[2J\x1b[1;1Habcdef\x1b[1;4H\x1b[2K");
    try testing.expectEqualStrings("", rowText(&t, 0, &buf));
}

test "insert and delete characters shift the line" {
    var t = try testTerm(8, 2);
    defer t.deinit();
    var buf: [64]u8 = undefined;

    t.write("abcdef\x1b[1;3H\x1b[2@");
    try testing.expectEqualStrings("ab  cdef", rowText(&t, 0, &buf));

    t.write("\x1b[2J\x1b[1;1Habcdef\x1b[1;3H\x1b[2P");
    try testing.expectEqualStrings("abef", rowText(&t, 0, &buf));

    t.write("\x1b[2J\x1b[1;1Habcdef\x1b[1;3H\x1b[2X");
    try testing.expectEqualStrings("ab  ef", rowText(&t, 0, &buf));
}

test "deleting lines does not push them into scrollback" {
    // DL rearranges the screen; only content scrolled past by a newline
    // belongs in the history.
    var t = try testTerm(4, 4);
    defer t.deinit();
    t.write("aa\r\nbb\r\ncc\r\ndd");
    try testing.expectEqual(@as(u32, 0), t.sb_len);
    t.write("\x1b[1;1H\x1b[2M");
    try testing.expectEqual(@as(u32, 0), t.sb_len);
}

test "resize failure leaves the terminal untouched" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var t = try Terminal.init(testing.allocator, 10, 4, 8);
    defer t.deinit();
    t.write("abc");

    // Swap in an allocator that refuses, then confirm nothing was committed.
    const good = t.gpa;
    t.gpa = failing.allocator();
    try testing.expectError(error.OutOfMemory, t.resize(20, 8));
    t.gpa = good;

    try testing.expectEqual(@as(u32, 10), t.cols);
    try testing.expectEqual(@as(u32, 4), t.rows);
    try testing.expectEqual(@as(usize, 40), t.cells.len);
    try testing.expectEqual(@as(u21, 'a'), t.cellAt(0, 0).ch);
}

test "insert and delete lines shift within the screen" {
    var t = try testTerm(4, 4);
    defer t.deinit();
    var buf: [64]u8 = undefined;

    t.write("aa\r\nbb\r\ncc\r\ndd");
    t.write("\x1b[2;1H\x1b[1L");
    try testing.expectEqualStrings("aa", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("bb", rowText(&t, 2, &buf));

    t.write("\x1b[2;1H\x1b[1M");
    try testing.expectEqualStrings("bb", rowText(&t, 1, &buf));
}

test "a scrolling region confines scrolling to its rows" {
    var t = try testTerm(4, 5);
    defer t.deinit();
    var buf: [64]u8 = undefined;
    t.write("1\r\n2\r\n3\r\n4\r\n5");
    // Region rows 2..4 (one-based), i.e. indices 1..3.
    t.write("\x1b[2;4r\x1b[4;1H\r\nX");
    try testing.expectEqualStrings("1", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("3", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("4", rowText(&t, 2, &buf));
    try testing.expectEqualStrings("X", rowText(&t, 3, &buf));
    try testing.expectEqualStrings("5", rowText(&t, 4, &buf));
}

test "SGR sets and clears attributes" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[1;4;7mX\x1b[0mY");
    const x = t.cellAt(0, 0);
    try testing.expect(x.attrs.bold);
    try testing.expect(x.attrs.underline);
    try testing.expect(x.attrs.inverse);
    const y = t.cellAt(0, 1);
    try testing.expect(!y.attrs.bold);
    try testing.expect(!y.attrs.underline);
    try testing.expect(!y.attrs.inverse);
}

test "SGR 22 clears bold and dim without touching the rest" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[1;2;4m\x1b[22mX");
    const c = t.cellAt(0, 0);
    try testing.expect(!c.attrs.bold);
    try testing.expect(!c.attrs.dim);
    try testing.expect(c.attrs.underline);
}

test "SGR colours: basic, bright, 256 and truecolor" {
    var t = try testTerm(10, 2);
    defer t.deinit();

    t.write("\x1b[31mA");
    try testing.expect(t.cellAt(0, 0).fg.eql(.{ .indexed = 1 }));

    t.write("\x1b[92mB");
    try testing.expect(t.cellAt(0, 1).fg.eql(.{ .indexed = 10 }));

    t.write("\x1b[38;5;208mC");
    try testing.expect(t.cellAt(0, 2).fg.eql(.{ .indexed = 208 }));

    t.write("\x1b[38;2;255;128;0mD");
    try testing.expect(t.cellAt(0, 3).fg.eql(Color.fromRgb(0xFF8000)));

    t.write("\x1b[48;2;1;2;3mE");
    try testing.expect(t.cellAt(0, 4).bg.eql(Color.fromRgb(0x010203)));

    t.write("\x1b[39;49mF");
    try testing.expect(t.cellAt(0, 5).fg.eql(.default));
    try testing.expect(t.cellAt(0, 5).bg.eql(.default));
}

test "a truncated extended colour does not consume later parameters" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    // 38;2 with too few components: the colour is dropped, not misparsed.
    t.write("\x1b[38;2;255mX");
    try testing.expect(t.cellAt(0, 0).fg.eql(.default));
}

test "colours resolve against the active theme" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[31mX");
    const cell = t.cellAt(0, 0);
    try testing.expectEqual(theme.dark.ansi[1], Terminal.resolve(cell, &theme.dark).fg);
    try testing.expectEqual(theme.light.ansi[1], Terminal.resolve(cell, &theme.light).fg);
    // Default colours follow the theme too, which is what makes a live theme
    // switch recolour text already on screen.
    const plain = Cell.blank;
    try testing.expectEqual(theme.dark.bg, Terminal.resolve(plain, &theme.dark).bg);
    try testing.expectEqual(theme.light.bg, Terminal.resolve(plain, &theme.light).bg);

    // Bold promotes basic ANSI 0-7 to bright 8-15, matching Tabby / xterm.
    t.write("\x1b[1;31mB");
    const bold_cell = t.cellAt(0, 1);
    try testing.expectEqual(theme.dark.ansi[9], Terminal.resolve(bold_cell, &theme.dark).fg);
}

test "inverse swaps foreground and background at resolve time" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[7mX");
    const r = Terminal.resolve(t.cellAt(0, 0), &theme.dark);
    try testing.expectEqual(theme.dark.bg, r.fg);
    try testing.expectEqual(theme.dark.fg, r.bg);
}

test "xterm256 covers the cube and the grey ramp" {
    try testing.expectEqual(theme.dark.ansi[3], Terminal.xterm256(3, &theme.dark));
    try testing.expectEqual(@as(u32, 0x000000), Terminal.xterm256(16, &theme.dark));
    try testing.expectEqual(@as(u32, 0xFFFFFF), Terminal.xterm256(231, &theme.dark));
    try testing.expectEqual(@as(u32, 0x080808), Terminal.xterm256(232, &theme.dark));
    try testing.expectEqual(@as(u32, 0xEEEEEE), Terminal.xterm256(255, &theme.dark));
}

test "an absurd cursor-movement parameter clamps instead of overflowing" {
    // The CSI parser saturates a runaway number at maxInt(u32) rather than
    // wrapping it. Adding that to the cursor position then overflowed, which
    // is a panic in a checked build and a nonsense position in a fast one --
    // and any program's output can ask for it, a remote shell included.
    var t = try testTerm(10, 4);
    defer t.deinit();

    t.write("\x1b[4294967295B"); // CUD
    try testing.expectEqual(@as(u32, 3), t.cursor_row);

    t.write("\x1b[4294967295C"); // CUF
    try testing.expectEqual(@as(u32, 9), t.cursor_col);

    t.write("\x1b[H\x1b[4294967295E"); // CNL
    try testing.expectEqual(@as(u32, 3), t.cursor_row);
    try testing.expectEqual(@as(u32, 0), t.cursor_col);

    // And the same from a position that is already part-way down.
    t.write("\x1b[2;5H\x1b[4294967290B\x1b[4294967290C");
    try testing.expectEqual(@as(u32, 3), t.cursor_row);
    try testing.expectEqual(@as(u32, 9), t.cursor_col);
}

test "an absurd scroll parameter blanks the screen rather than hanging" {
    // `for (0..param)` took the number literally: four billion scrolls on the
    // thread that draws, which is a frozen window. The result of scrolling a
    // region further than its own height is the same blank region either way.
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("ab\r\ncd\r\nef");

    t.write("\x1b[4294967295S");
    for (0..t.rows) |r| {
        for (0..t.cols) |c| {
            try testing.expectEqual(@as(u21, ' '), t.cellAt(@intCast(r), @intCast(c)).ch);
        }
    }

    t.write("gh\x1b[4294967295T");
    for (0..t.rows) |r| {
        for (0..t.cols) |c| {
            try testing.expectEqual(@as(u21, ' '), t.cellAt(@intCast(r), @intCast(c)).ch);
        }
    }
}

test "a colour change does not cancel a pending wrap" {
    // Writing in the last column leaves the cursor there with the wrap owed;
    // the next character starts the row below. An attribute change in between
    // must not cancel that -- it used to, and the character that should have
    // begun the next row went over the last column instead, losing it and
    // putting every column after it out by one. Shells colour a suggestion a
    // character at a time, so a long line walked steadily out of step.
    var t = try testTerm(4, 3);
    defer t.deinit();

    t.write("abcd");
    try testing.expect(t.wrap_pending);
    t.write("\x1b[31m");
    try testing.expect(t.wrap_pending);
    t.write("e");

    try testing.expectEqual(@as(u32, 1), t.cursor_row);
    try testing.expectEqual(@as(u32, 1), t.cursor_col);
    try testing.expectEqual(@as(u21, 'd'), t.cellAt(0, 3).ch);
    try testing.expectEqual(@as(u21, 'e'), t.cellAt(1, 0).ch);
}

test "moving the cursor does cancel a pending wrap" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("abcd");
    try testing.expect(t.wrap_pending);
    t.write("\x1b[D"); // one to the left
    try testing.expect(!t.wrap_pending);
    t.write("X");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u21, 'X'), t.cellAt(0, 2).ch);
}

test "leaving the alternate screen gives the mouse back" {
    // A full-screen program that is interrupted often puts the screen back and
    // forgets to turn mouse reporting off. Left on, the next click is sent to
    // the shell, which has no idea what it is and prints it -- `51;66;7M` and
    // the like, sitting on the command line.
    var t = try testTerm(10, 4);
    defer t.deinit();

    t.write("\x1b[?1049h\x1b[?1000h\x1b[?1006h");
    try testing.expect(t.mouse.wants());
    try testing.expect(t.onAltScreen());

    t.write("\x1b[?1049l");
    try testing.expect(!t.onAltScreen());
    try testing.expect(!t.mouse.wants());
    try testing.expect(!t.mouse.sgr);
}

test "a row of the viewport names its place in the whole buffer" {
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd\r\neee");
    // Two lines have gone to history; the screen holds the last three.
    try testing.expectEqual(@as(u32, 2), t.sb_len);

    // At the bottom, the top of the screen is the first row after the history.
    try testing.expectEqual(@as(u32, 2), t.absRow(0));
    try testing.expectEqual(@as(u32, 4), t.absRow(2));

    // Scrolled all the way back, it is the oldest row there is.
    t.scrollView(2);
    try testing.expectEqual(@as(u32, 0), t.absRow(0));
    try testing.expectEqual(@as(u32, 5), t.absRows());
}

test "a selection keeps its text when the view scrolls" {
    // Held in viewport rows, a selection is dragged along by a scroll and ends
    // up over whatever slid underneath it -- which is why selecting across a
    // scroll could not be done at all. Held against the buffer, the view moves
    // over it instead.
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd\r\neee");

    // The second row of the history, which is "bbb".
    const sel = Selection{
        .anchor_row = 1,
        .anchor_col = 0,
        .head_row = 1,
        .head_col = 3,
        .active = true,
    };
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("bbb", selectedText(&t, sel, &buf));

    t.scrollView(2);
    try testing.expectEqualStrings("bbb", selectedText(&t, sel, &buf));

    t.scrollView(-2);
    try testing.expectEqualStrings("bbb", selectedText(&t, sel, &buf));
}

test "a selection can span the history and the screen" {
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd\r\neee");

    // From the oldest row in history to the last on screen.
    const sel = Selection{
        .anchor_row = 0,
        .anchor_col = 0,
        .head_row = 4,
        .head_col = 3,
        .active = true,
    };
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("aaa\nbbb\nccc\nddd\neee", selectedText(&t, sel, &buf));
}

test "the screen reads right after the ring has been round" {
    // Rows are held in a ring, so a screen that has scrolled more times than
    // it has rows has been round more than once. Nothing above this file knows
    // that, and the rows must still answer to their logical numbers.
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("L0\r\nL1\r\nL2\r\nL3\r\nL4\r\nL5\r\nL6\r\nL7\r\nL8\r\nL9");

    try testing.expectEqual(@as(u21, 'L'), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, '7'), t.cellAt(0, 1).ch);
    try testing.expectEqual(@as(u21, '8'), t.cellAt(1, 1).ch);
    try testing.expectEqual(@as(u21, '9'), t.cellAt(2, 1).ch);
}

test "a continuation flag stays with its own row across a scroll" {
    // `wrapped` is one entry per row, so it has to turn with the ring. Indexed
    // straight, the cells and the flags would disagree about which row is
    // which, and reflow would join the wrong lines together.
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("abcdefgh"); // wraps from the first row onto the second
    try testing.expect(t.srcWrapped(t.sb_len));
    t.write("\r\nxx\r\nyy\r\nzz"); // scroll it around

    // The wrapped line has gone to history; the plain rows on screen are not
    // marked as running on.
    try testing.expect(!t.srcWrapped(t.sb_len));
    try testing.expect(!t.srcWrapped(t.sb_len + 1));
}

test "erasing to the end of the screen works with the ring turned" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd"); // one scroll, so the ring has turned

    t.write("\x1b[2;2H\x1b[J"); // to the middle row, erase onwards
    try testing.expectEqual(@as(u21, 'b'), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, 'c'), t.cellAt(1, 0).ch);
    try testing.expectEqual(@as(u21, ' '), t.cellAt(1, 1).ch);
    try testing.expectEqual(@as(u21, ' '), t.cellAt(2, 0).ch);
}

test "erasing to the start of the screen works with the ring turned" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");

    t.write("\x1b[2;2H\x1b[1J"); // erase from the start up to the cursor
    try testing.expectEqual(@as(u21, ' '), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, ' '), t.cellAt(1, 1).ch);
    try testing.expectEqual(@as(u21, 'c'), t.cellAt(1, 2).ch);
    try testing.expectEqual(@as(u21, 'd'), t.cellAt(2, 0).ch);
}

test "the alternate screen hands the ring back as it found it" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");

    t.write("\x1b[?1049h");
    t.write("zzz\r\nyyy\r\nxxx\r\nwww"); // turn the alternate screen's own ring
    t.write("\x1b[?1049l");

    try testing.expectEqual(@as(u21, 'b'), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, 'c'), t.cellAt(1, 0).ch);
    try testing.expectEqual(@as(u21, 'd'), t.cellAt(2, 0).ch);
}

test "a resize with the ring turned keeps the screen in order" {
    var t = try testTerm(4, 3);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc\r\nddd");

    try t.resize(4, 4);
    // Whatever the reflow decides to keep, it must be in the right order and
    // the ring must start again from the top.
    try testing.expectEqual(@as(u32, 0), t.row_base);
    var last: u21 = 0;
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) {
        const c = t.cellAt(r, 0).ch;
        if (c == ' ') continue;
        try testing.expect(c > last);
        last = c;
    }
    try testing.expectEqual(@as(u21, 'd'), last);
}

test "mouse reporting modes are tracked" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    try testing.expect(!t.mouse.wants());

    t.write("\x1b[?1000h");
    try testing.expect(t.mouse.buttons);
    try testing.expect(t.mouse.wants());

    t.write("\x1b[?1002h\x1b[?1006h");
    try testing.expect(t.mouse.drag);
    try testing.expect(t.mouse.sgr);

    t.write("\x1b[?1000l\x1b[?1002l");
    try testing.expect(!t.mouse.wants());
    try testing.expect(t.mouse.sgr); // the encoding is not a request
}

test "a reset stops mouse reporting" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[?1003h\x1b[?1006h\x1bc");
    try testing.expect(!t.mouse.wants());
    try testing.expect(!t.mouse.sgr);
}

test "the SGR encoding writes a readable, unbounded report" {
    const mode = MouseMode{ .buttons = true, .sgr = true };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\x1b[<0;1;1M", mode.encode(&buf, 0, 0, 0, true));
    try testing.expectEqualStrings("\x1b[<0;1;1m", mode.encode(&buf, 0, 0, 0, false));
    // Wheel up, well past the column the old encoding could reach.
    try testing.expectEqualStrings("\x1b[<64;301;51M", mode.encode(&buf, 64, 300, 50, true));
}

test "the original encoding offsets its fields and gives up past its limit" {
    const mode = MouseMode{ .buttons = true };
    var buf: [32]u8 = undefined;

    const press = mode.encode(&buf, 0, 0, 0, true);
    try testing.expectEqualSlices(u8, &.{ 0x1b, '[', 'M', 32, 33, 33 }, press);

    // Release is button 3 whichever was let go.
    const release = mode.encode(&buf, 2, 4, 9, false);
    try testing.expectEqualSlices(u8, &.{ 0x1b, '[', 'M', 35, 37, 42 }, release);

    // Beyond 223 columns it cannot say where the pointer is, so it says
    // nothing rather than something wrong.
    try testing.expectEqual(@as(usize, 0), mode.encode(&buf, 0, 300, 5, true).len);
}

test "bracketed paste mode is tracked" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    try testing.expect(!t.bracketed_paste);
    t.write("\x1b[?2004h");
    try testing.expect(t.bracketed_paste);
    t.write("\x1b[?2004l");
    try testing.expect(!t.bracketed_paste);
}

test "a reset turns bracketed paste back off" {
    // Otherwise a shell that crashed with it on would leave the next one
    // receiving markers it never asked for.
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[?2004h\x1bc");
    try testing.expect(!t.bracketed_paste);
}

test "several private modes in one sequence all apply" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[?25;2004h");
    try testing.expect(t.cursor_visible);
    try testing.expect(t.bracketed_paste);
}

test "DECTCEM toggles the cursor" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[?25l");
    try testing.expect(!t.cursor_visible);
    t.write("\x1b[?25h");
    try testing.expect(t.cursor_visible);
}

test "the alternate screen is swapped in and restored" {
    var t = try testTerm(6, 2);
    defer t.deinit();
    var buf: [64]u8 = undefined;
    t.write("main");
    try testing.expect(!t.onAltScreen());

    t.write("\x1b[?1049h");
    try testing.expect(t.onAltScreen());
    try testing.expectEqualStrings("", rowText(&t, 0, &buf));
    t.write("alt");
    try testing.expectEqualStrings("alt", rowText(&t, 0, &buf));

    t.write("\x1b[?1049l");
    try testing.expect(!t.onAltScreen());
    try testing.expectEqualStrings("main", rowText(&t, 0, &buf));
}

test "the alternate screen does not pollute scrollback" {
    var t = try testTerm(4, 2);
    defer t.deinit();
    t.write("\x1b[?1049h");
    t.write("a\r\nb\r\nc\r\nd");
    try testing.expectEqual(@as(u32, 0), t.sb_len);
    t.write("\x1b[?1049l");
}

test "save and restore cursor, both DECSC and CSI s" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    t.write("\x1b[3;5H\x1b7\x1b[9;9H\x1b8");
    try testing.expectEqual(@as(u32, 2), t.cursor_row);
    try testing.expectEqual(@as(u32, 4), t.cursor_col);

    t.write("\x1b[2;3H\x1b[s\x1b[9;9H\x1b[u");
    try testing.expectEqual(@as(u32, 1), t.cursor_row);
    try testing.expectEqual(@as(u32, 2), t.cursor_col);
}

test "reset restores the initial state" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("\x1b[31;1mtext\x1b[?25l\x1bc");
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
    try testing.expect(t.cursor_visible);
    try testing.expect(!t.attrs.bold);
    try testing.expect(t.fg.eql(.default));
    for (t.cells) |c| try testing.expectEqual(@as(u21, ' '), c.ch);
}

test "OSC 0 and 2 set the window title" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b]0;first\x07");
    try testing.expectEqualStrings("first", t.titleSlice());

    // ST-terminated form.
    t.write("\x1b]2;second\x1b\\");
    try testing.expectEqualStrings("second", t.titleSlice());
    try testing.expectEqual(ParseState.ground, t.state);
}

test "an unrelated OSC code leaves the title alone" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b]0;keep\x07");
    t.write("\x1b]52;c;cGF5bG9hZA==\x07");
    try testing.expectEqualStrings("keep", t.titleSlice());
}

test "OSC 52 puts decoded text on the clipboard, and is never read back" {
    var t = try testTerm(20, 2);
    defer t.deinit();
    t.write("\x1b]52;c;aGVsbG8gd29ybGQ=\x07");
    const got = t.takeClipboard().?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello world", got);
    try testing.expect(t.takeClipboard() == null);

    // Split across writes and terminated by ST, as a pty read may deliver it.
    t.write("\x1b]52;;aGk");
    t.write("=\x1b\\");
    const split = t.takeClipboard().?;
    defer testing.allocator.free(split);
    try testing.expectEqualStrings("hi", split);

    t.write("\x1b]52;c;?\x07");
    t.write("\x1b]52;c;!!!\x07");
    try testing.expect(t.takeClipboard() == null);
    try testing.expectEqualStrings("", t.titleSlice());
}

test "urlAt finds the link under a cell, across a soft wrap" {
    var t = try testTerm(20, 3);
    defer t.deinit();
    t.write("see (https://example.com/a_b).");
    var buf: [256]u8 = undefined;
    // Column 10 on the first row and column 2 on the wrapped second row.
    try testing.expectEqualStrings("https://example.com/a_b", urlAt(&t, 0, 10, &buf).?);
    try testing.expectEqualStrings("https://example.com/a_b", urlAt(&t, 1, 2, &buf).?);
    try testing.expect(urlAt(&t, 0, 1, &buf) == null); // "see"
    try testing.expect(urlAt(&t, 1, 9, &buf) == null); // the trailing ")."

    // Folded by the program with a hard newline rather than by the terminal.
    var h = try testTerm(10, 3);
    defer h.deinit();
    h.write("https://ex\r\nample.com\r\nnext");
    try testing.expectEqualStrings("https://example.com", urlAt(&h, 0, 2, &buf).?);
    try testing.expectEqualStrings("https://example.com", urlAt(&h, 1, 3, &buf).?);

    var u = try testTerm(30, 2);
    defer u.deinit();
    u.write("javascript://x ftp://h/f");
    try testing.expect(urlAt(&u, 0, 3, &buf) == null);
    try testing.expectEqualStrings("ftp://h/f", urlAt(&u, 0, 17, &buf).?);
}

test "an over-long OSC title is truncated, not overflowed" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b]0;");
    for (0..MAX_TITLE * 3) |_| t.write("x");
    t.write("\x07");
    try testing.expect(t.title_len <= MAX_TITLE);
}

test "escape sequences split across writes still parse" {
    // A pty read can end anywhere, so the parser must hold its state.
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("\x1b");
    t.write("[");
    t.write("3");
    t.write("1");
    t.write("m");
    t.write("X");
    try testing.expect(t.cellAt(0, 0).fg.eql(.{ .indexed = 1 }));

    t.write("\x1b[1;");
    t.write("5HY");
    try testing.expectEqual(@as(u21, 'Y'), t.cellAt(0, 4).ch);
}

test "UTF-8 is decoded, including across a write boundary" {
    var t = try testTerm(20, 2);
    defer t.deinit();
    t.write("Привет");
    try testing.expectEqual(@as(u21, 'П'), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, 'т'), t.cellAt(0, 5).ch);
    try testing.expectEqual(@as(u32, 6), t.cursor_col);

    const snowman = "\xE2\x98\x83"; // U+2603
    t.write(snowman[0..1]);
    t.write(snowman[1..2]);
    t.write(snowman[2..3]);
    try testing.expectEqual(@as(u21, 0x2603), t.cellAt(0, 6).ch);
}

test "invalid UTF-8 becomes the replacement character" {
    var t = try testTerm(20, 2);
    defer t.deinit();
    t.write("\xFFA");
    try testing.expectEqual(std.unicode.replacement_character, t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u21, 'A'), t.cellAt(0, 1).ch);

    // A truncated multi-byte sequence followed by ASCII.
    t.write("\xE2\x98" ++ "B");
    try testing.expectEqual(std.unicode.replacement_character, t.cellAt(0, 2).ch);
    try testing.expectEqual(@as(u21, 'B'), t.cellAt(0, 3).ch);
}

test "an ESC m sequence terminates instead of hanging" {
    // The old hand-rolled SGR reader never advanced past digits, so any
    // `ESC m` followed by a number looped forever.
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1bm5X");
    try testing.expectEqual(ParseState.ground, t.state);
    try testing.expectEqual(@as(u21, '5'), t.cellAt(0, 0).ch);
}

test "absurd CSI parameters saturate instead of wrapping" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("\x1b[99999999999999999999;1H");
    try testing.expectEqual(@as(u32, 3), t.cursor_row);
}

test "more CSI parameters than the limit are dropped safely" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("\x1b[");
    for (0..MAX_PARAMS * 4) |_| t.write("1;");
    t.write("m");
    try testing.expectEqual(ParseState.ground, t.state);
    try testing.expect(t.param_count <= MAX_PARAMS);
}

test "unknown and private sequences are swallowed whole" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x1b[>4;2mA");
    try testing.expectEqual(@as(u21, 'A'), t.cellAt(0, 0).ch);
    try testing.expectEqual(@as(u32, 1), t.cursor_col);

    t.write("\x1bP1;2|payload\x1b\\B");
    try testing.expectEqual(@as(u21, 'B'), t.cellAt(0, 1).ch);

    t.write("\x1b(0C");
    try testing.expectEqual(@as(u21, 'C'), t.cellAt(0, 2).ch);
}

test "BEL raises the bell flag without printing" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("\x07");
    try testing.expect(t.bell);
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
}

test "a shorter window pushes the top into history and keeps the cursor" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    t.write("abc");
    t.cursor_row = 9;
    t.cursor_col = 19;
    try t.resize(10, 5);
    try testing.expectEqual(@as(u32, 10), t.cols);
    try testing.expectEqual(@as(u32, 5), t.rows);
    try testing.expectEqual(@as(usize, 50), t.cells.len);
    try testing.expectEqual(@as(u32, 4), t.scroll_bot);
    // The cursor sat two rows into a line that is now twice as tall, and the
    // screen stays anchored to it.
    try testing.expectEqual(@as(u32, 4), t.cursor_row);
    try testing.expectEqual(@as(u32, 9), t.cursor_col);
    // The text scrolled off the top rather than being dropped.
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abc", sliceText(t.scrollbackRow(6).?, &buf));
}

test "resize to zero is clamped rather than underflowing" {
    var t = try testTerm(20, 10);
    defer t.deinit();
    try t.resize(0, 0);
    try testing.expectEqual(@as(u32, 1), t.cols);
    try testing.expectEqual(@as(u32, 1), t.rows);
    try testing.expectEqual(@as(u32, 0), t.scroll_bot);
    t.write("x");
    try testing.expectEqual(@as(u21, 'x'), t.cellAt(0, 0).ch);
}

test "resize while on the alternate screen keeps both buffers sized" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("\x1b[?1049h");
    try t.resize(20, 8);
    try testing.expectEqual(@as(usize, 160), t.cells.len);
    try testing.expectEqual(@as(usize, 160), t.alt.?.len);
    t.write("\x1b[?1049l");
}

test "a width change keeps the scrollback, re-laid at the new width" {
    // Dragging the window used to empty the history, which is exactly when
    // someone is trying to see more of it.
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc");
    const rows = t.sb_len;
    try testing.expect(rows > 0);

    try t.resize(9, 2);
    try testing.expectEqual(rows, t.sb_len);
    const row = t.scrollbackRow(1).?;
    try testing.expectEqual(@as(usize, 9), row.len);
    try testing.expectEqual(@as(u21, 'a'), row[0].ch);
    try testing.expectEqual(@as(u21, ' '), row[8].ch); // padded, not garbage
}

test "narrowing re-wraps the stored rows instead of clipping them" {
    var t = try testTerm(10, 2);
    defer t.deinit();
    t.write("abcdefghij\r\nklmnopqrst\r\nz");
    try t.resize(4, 2);
    // Each ten-column line becomes three four-column ones; nothing is lost.
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("abcd", sliceText(t.scrollbackRow(5).?, &buf));
    try testing.expectEqualStrings("efgh", sliceText(t.scrollbackRow(4).?, &buf));
    try testing.expectEqualStrings("ij", sliceText(t.scrollbackRow(3).?, &buf));
    try testing.expectEqualStrings("klmn", sliceText(t.scrollbackRow(2).?, &buf));
    try testing.expectEqualStrings("opqr", sliceText(t.scrollbackRow(1).?, &buf));
    try testing.expectEqualStrings("st", sliceText(t.viewRow(0), &buf));
    try testing.expectEqualStrings("z", sliceText(t.viewRow(1), &buf));
}

test "widening re-joins a line that only wrapped because it had to" {
    // The reported bug: zooming in left old output boxed into the column
    // count it happened to be printed at.
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("the quick brown fox");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("the quick", rowText(&t, 0, &buf)); // trailing blank trimmed
    try testing.expectEqualStrings("brown fox", rowText(&t, 1, &buf));

    try t.resize(30, 4);
    try testing.expectEqualStrings("the quick brown fox", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("", rowText(&t, 1, &buf));
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
    try testing.expectEqual(@as(u32, 19), t.cursor_col);
}

test "a line ended by a line feed is never joined to the next" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("abcdefghij\r\nklm");
    // Ten columns exactly, then an explicit newline: two lines, not one wrap.
    try t.resize(30, 4);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abcdefghij", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("klm", rowText(&t, 1, &buf));
}

test "a wrapped line comes back unchanged from a narrow round trip" {
    var t = try testTerm(20, 6);
    defer t.deinit();
    const line = "0123456789abcdefghijklmnopqrstuvwxyz";
    t.write(line);
    try t.resize(7, 6);
    try t.resize(20, 6);

    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (0..3) |row| {
        var row_buf: [64]u8 = undefined;
        const text = rowText(&t, @intCast(row), &row_buf);
        @memcpy(buf[n..][0..text.len], text);
        n += text.len;
    }
    try testing.expectEqualStrings(line, buf[0..n]);
}

test "re-wrapping carries colours and attributes with the text" {
    var t = try testTerm(6, 3);
    defer t.deinit();
    t.write("\x1b[31mredredred");
    try t.resize(20, 3);
    for (0..9) |c| {
        try testing.expect(Color.eql(.{ .indexed = 1 }, t.cellAt(0, @intCast(c)).fg));
    }
}

test "the alternate screen is clipped rather than re-wrapped" {
    // Programs that own the alternate screen redraw on SIGWINCH; re-wrapping
    // what they drew would only garble a frame they are about to replace.
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("\x1b[?1049habcdefghij");
    try t.resize(20, 3);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abcdefghij", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("", rowText(&t, 1, &buf));
}

test "the primary screen keeps its wrap flags across the alternate screen" {
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("the quick brown fox");
    t.write("\x1b[?1049h");
    t.write("\x1b[?1049l");
    try t.resize(30, 3);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("the quick brown fox", rowText(&t, 0, &buf));
}

test "fuzzing writes against resizes never panics or loses the cursor" {
    var t = try Terminal.init(testing.allocator, 20, 6, 200);
    defer t.deinit();
    var prng = std.Random.DefaultPrng.init(0x5E51E);
    const rand = prng.random();
    var buf: [64]u8 = undefined;

    for (0..300) |_| {
        const n = rand.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = switch (rand.intRangeAtMost(u8, 0, 3)) {
            0 => '\n',
            1 => '\r',
            else => rand.intRangeAtMost(u8, 'a', 'z'),
        };
        t.write(buf[0..n]);
        try t.resize(
            rand.intRangeAtMost(u32, 1, 40),
            rand.intRangeAtMost(u32, 1, 12),
        );
        try testing.expect(t.cursor_row < t.rows);
        try testing.expect(t.cursor_col < t.cols);
        try testing.expectEqual(@as(usize, t.cols) * t.rows, t.cells.len);
        try testing.expectEqual(@as(usize, t.rows), t.wrapped.len);
        try testing.expect(t.sb_len <= t.sb_rows);
        try testing.expectEqual(@as(usize, t.sb_rows) * t.cols, t.sb.len);
        try testing.expectEqual(@as(usize, t.sb_rows), t.sb_wrapped.len);
        try testing.expect(t.historyBytes() <= t.memory_budget + @as(usize, t.cols) * @sizeOf(Cell));
    }
}

test "a taller window pulls rows back out of the history" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("aaa\r\nbbb\r\nccc");
    try testing.expect(t.sb_len > 0);
    try t.resize(5, 4);
    // Two more rows of room, and the history had one row to give back.
    try testing.expectEqual(@as(u32, 0), t.sb_len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("aaa", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("bbb", rowText(&t, 1, &buf));
    try testing.expectEqualStrings("ccc", rowText(&t, 2, &buf));
    try testing.expectEqual(@as(u32, 2), t.cursor_row);
}

test "fuzzing the parser with arbitrary bytes never panics" {
    var t = try testTerm(20, 6);
    defer t.deinit();
    var prng = std.Random.DefaultPrng.init(0x7A7ABB);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    for (0..400) |_| {
        rand.bytes(&buf);
        t.write(&buf);
    }
    // The invariants the rest of the code relies on must still hold.
    try testing.expect(t.cursor_row < t.rows);
    try testing.expect(t.cursor_col < t.cols);
    try testing.expect(t.scroll_top <= t.scroll_bot);
    try testing.expect(t.scroll_bot < t.rows);
    if (t.onAltScreen()) t.write("\x1b[?1049l");
}

test "fuzzing with escape-heavy input never panics" {
    var t = try testTerm(12, 4);
    defer t.deinit();
    var prng = std.Random.DefaultPrng.init(99);
    const rand = prng.random();
    const alphabet = "\x1b[];?0123456789mHJKABCDsuhlr\x07\\P(";
    var buf: [128]u8 = undefined;
    for (0..2000) |_| {
        for (&buf) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        t.write(&buf);
    }
    try testing.expect(t.cursor_row < t.rows);
    try testing.expect(t.cursor_col < t.cols);
    if (t.onAltScreen()) t.write("\x1b[?1049l");
}

test "fuzzing resize, scrolling and selection together never panics or leaks" {
    // The suite above fuzzes writing into a terminal of one fixed size. What
    // that never reaches is the interesting part of the ring: `row_base` moving
    // under a resize, the scrollback filling and being read back through a
    // scrolled viewport, and a selection held in absolute rows while the rows
    // it names retire into history. Every reader is called on every round, so
    // an index that escapes its buffer is caught where it happens rather than
    // whenever the renderer next runs.
    const seqs = [_][]const u8{
        "\x1b[2J",                                                            "\x1b[H",    "\x1b[999;999H", "\x1b[?1049h",
        "\x1b[?1049l",                                                        "\x1b[999S", "\x1b[999T",     "\x1b[999L",
        "\x1b[999M",                                                          "\x1b[999B", "\x1b[999C",     "\x1b[1;1r",
        "\x1b[3;7r",                                                          "\x1b[0m",   "\x1b[7m",       "\x1b[999X",
        "\x1b[999@",                                                          "\x1b[999P", "\x1b[J",        "\x1b[1J",
        "\x1b]0;t\x07",                                                       "\r\n",      "\n",            "\x1b[K",
        "long line that certainly wraps around the edge of a narrow screen ",
    };

    var prng = std.Random.DefaultPrng.init(4242);
    const rand = prng.random();

    for (0..40) |round| {
        const cols = 1 + rand.uintLessThan(u32, 40);
        const rows = 1 + rand.uintLessThan(u32, 16);
        var t = try Terminal.init(testing.allocator, cols, rows, rand.uintLessThan(u32, 24));
        defer t.deinit();

        for (0..120) |_| {
            switch (rand.uintLessThan(u8, 8)) {
                0, 1, 2 => t.write(seqs[rand.uintLessThan(usize, seqs.len)]),
                3 => try t.resize(1 + rand.uintLessThan(u32, 40), 1 + rand.uintLessThan(u32, 16)),
                4 => t.scrollView(rand.intRangeAtMost(i32, -40, 40)),
                5 => t.scrollToBottom(),
                6 => {
                    // Every row, through every accessor the renderer uses.
                    for (0..t.rows) |r| {
                        const row: u32 = @intCast(r);
                        try testing.expectEqual(t.cols, t.viewRow(row).len);
                        try testing.expect(t.absRow(row) <= t.absRows());
                        _ = t.cellAt(row, rand.uintLessThan(u32, t.cols));
                    }
                    for (0..t.absRows()) |i| {
                        try testing.expectEqual(t.cols, t.srcRow(@intCast(i)).len);
                    }
                },
                7 => {
                    // Rows and columns deliberately reach past the end: a
                    // selection outlives the text it named once that text has
                    // scrolled away, and clamping it is this function's job.
                    const n = t.absRows();
                    const sel = Selection{
                        .anchor_row = rand.uintLessThan(u32, n + 3),
                        .anchor_col = rand.uintLessThan(u32, t.cols + 3),
                        .head_row = rand.uintLessThan(u32, n + 3),
                        .head_col = rand.uintLessThan(u32, t.cols + 3),
                        .active = true,
                    };
                    var buf: [8 * 1024]u8 = undefined;
                    const text = selectedText(&t, sel, &buf);
                    try testing.expect(text.len <= buf.len);
                },
                else => unreachable,
            }

            // Invariants that must hold after every single operation.
            try testing.expect(t.cursor_row < t.rows);
            try testing.expect(t.cursor_col < t.cols);
            try testing.expect(t.scroll_top <= t.scroll_bot);
            try testing.expect(t.scroll_bot < t.rows);
            try testing.expect(t.row_base < t.rows);
            try testing.expect(t.sb_len <= t.sb_rows);
            try testing.expect(t.view_offset <= t.sb_len);
        }
        _ = round;
    }
}

test "resizing on the alternate screen does not leave the ring turned" {
    // Found by fuzzing. Entering the alternate screen puts the main screen's
    // turn aside in `alt_base`; a resize rebuilds both buffers in order and so
    // makes that turn meaningless, and one taken while the screen was taller
    // is not even a row of the shorter one. Restored as it was, the screen came
    // back rotated: `physRow` maps through `% rows`, so nothing reads out of
    // bounds and nothing crashes -- the rows simply appear in the wrong order,
    // and every row written afterwards lands in the wrong place.
    var t = try testTerm(8, 4);
    defer t.deinit();

    // Scroll the main screen so its ring is turned; four full screens of
    // output leave `row_base` somewhere other than zero.
    for (0..9) |i| {
        var buf: [8]u8 = undefined;
        t.write(std.mem.print(&buf, "L{d}\r\n", .{i}) catch unreachable);
    }
    try testing.expect(t.row_base != 0);

    t.write("\x1b[?1049h"); // into the alternate screen
    try testing.expectEqual(@as(u32, 0), t.row_base);
    try testing.expect(t.alt_base != 0);

    try t.resize(8, 2); // shrink past the turn that was put aside
    t.write("\x1b[?1049l"); // and back out

    try testing.expect(t.row_base < t.rows);

    // The restored screen must read in order, not rotated: what is written now
    // has to appear on the row it was written to.
    t.write("\x1b[H\x1b[2Jtop\r\nbot");
    var line: [8]u8 = undefined;
    try testing.expectEqualStrings("top", rowText(&t, 0, &line));
    try testing.expectEqualStrings("bot", rowText(&t, 1, &line));
}

test "only a program that asked for motion is told about it" {
    const buttons_only = MouseMode{ .buttons = true };
    try testing.expect(!buttons_only.wantsMotion(false));
    try testing.expect(!buttons_only.wantsMotion(true));

    // 1002: while a button is down, and only then.
    const on_drag = MouseMode{ .buttons = true, .drag = true };
    try testing.expect(!on_drag.wantsMotion(false));
    try testing.expect(on_drag.wantsMotion(true));

    // 1003: always.
    const always = MouseMode{ .buttons = true, .drag = true, .any_motion = true };
    try testing.expect(always.wantsMotion(false));
    try testing.expect(always.wantsMotion(true));
}

test "a motion report carries the motion bit and the button held" {
    try testing.expectEqual(@as(u8, 32), MouseMode.motionCode(0)); // left held
    try testing.expectEqual(@as(u8, 33), MouseMode.motionCode(1));
    try testing.expectEqual(@as(u8, 34), MouseMode.motionCode(2));
    // Nothing held: the same button field a release uses, plus the bit.
    try testing.expectEqual(@as(u8, 35), MouseMode.motionCode(null));

    // And it encodes as a press, since motion has no release of its own.
    const m = MouseMode{ .any_motion = true, .sgr = true };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\x1b[<35;4;2M", m.encode(&buf, MouseMode.motionCode(null), 3, 1, true));
}

test "text is selectable on the alternate screen" {
    // Where a full-screen program lives: an editor, a pager, a coding agent.
    // Nothing covered it, and it is the one case where the rows a selection
    // names are not the rows history holds -- entering the alternate screen
    // leaves the main screen's scrollback in place while the screen itself is
    // replaced, so `srcRow` has to answer from the live screen for every row a
    // click can reach.
    var t = try testTerm(8, 3);
    defer t.deinit();

    // Give the main screen some history first, so `sb_len` is not zero and the
    // absolute rows a selection is held in do not start at the screen.
    for (0..6) |i| {
        var buf: [8]u8 = undefined;
        t.write(std.mem.print(&buf, "old{d}\r\n", .{i}) catch unreachable);
    }
    try testing.expect(t.sb_len > 0);

    t.write("\x1b[?1049h"); // into the alternate screen
    t.write("\x1b[H\x1b[2Jhello\r\nworld");

    // What a click on the first visible row produces.
    const sel = Selection{
        .anchor_row = t.absRow(0),
        .anchor_col = 0,
        .head_row = t.absRow(1),
        .head_col = 5,
        .active = true,
    };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("hello\nworld", selectedText(&t, sel, &buf));
}

test "emoji width, variation selectors, skin tones and ZWJ sequences align columns" {
    var t = try testTerm(12, 2);
    defer t.deinit();
    // ✔️ (2) + a (1) + 👍🏽 (2) + b (1) + 👨‍💻 (2) = 8 columns total.
    t.write("\u{2714}\u{FE0F}a\u{1F44D}\u{1F3FD}b\u{1F468}\u{200D}\u{1F4BB}!");
    try testing.expectEqual(@as(u32, 9), t.cursor_col);
    try testing.expect(t.cellAt(0, 0).attrs.wide);
    try testing.expectEqual(@as(u21, 0), t.cellAt(0, 1).ch);
    try testing.expectEqual(@as(u21, 'a'), t.cellAt(0, 2).ch);
    try testing.expect(t.cellAt(0, 3).attrs.wide);
    try testing.expectEqual(@as(u21, 'b'), t.cellAt(0, 5).ch);
    try testing.expect(t.cellAt(0, 6).attrs.wide);
    try testing.expectEqual(@as(u21, '!'), t.cellAt(0, 8).ch);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("\u{2714}a\u{1F44D}b\u{1F468}!", rowText(&t, 0, &buf));
}

test "wide character at last column wraps whole onto the next row" {
    var t = try testTerm(5, 2);
    defer t.deinit();
    t.write("abcd\u{1F680}x");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("abcd", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("\u{1F680}x", rowText(&t, 1, &buf));
    try testing.expect(t.wrapped[0]);
    try testing.expectEqual(@as(u32, 3), t.cursor_col);
}

test "colon-separated SGR sequences parse without printing garbage" {
    var t = try testTerm(20, 2);
    defer t.deinit();
    t.write("\x1b[4:3;38:2::255:128:0;58:2::1:2:3mhi\x1b[4:0m!");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("hi!", rowText(&t, 0, &buf));
    const h = t.cellAt(0, 0);
    try testing.expect(h.attrs.underline);
    try testing.expect(h.fg.eql(Color.fromRgb(0xFF8000)));
    try testing.expect(!t.cellAt(0, 2).attrs.underline);
}

test "DECAWM (?7l) disables auto-wrap at the right margin" {
    var t = try testTerm(4, 2);
    defer t.deinit();
    t.write("\x1b[?7labcdef");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("abcf", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("", rowText(&t, 1, &buf));
    try testing.expectEqual(@as(u32, 0), t.cursor_row);
}

test "synchronized output (?2026), REP (CSI b) and CPR (CSI 6n) work" {
    var t = try testTerm(10, 4);
    defer t.deinit();
    t.write("\x1b[?2026hA\x1b[3b\x1b[2;5H\x1b[6n\x1b[?2026l");
    try testing.expect(!t.sync_output);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("AAAA", rowText(&t, 0, &buf));
    var reply: [64]u8 = undefined;
    try testing.expectEqualStrings("\x1b[2;5R", t.takeReply(&reply));
}

test "resizing on the alternate screen preserves the primary screen contents" {
    var t = try testTerm(10, 3);
    defer t.deinit();
    t.write("saved\r\nline2");
    t.write("\x1b[?1049h");
    try t.resize(12, 4);
    t.write("\x1b[?1049l");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("saved", rowText(&t, 0, &buf));
    try testing.expectEqualStrings("line2", rowText(&t, 1, &buf));
}

test "soft-wrapped lines copy without inserting artificial newlines" {
    var t = try testTerm(5, 3);
    defer t.deinit();
    t.write("abcdefgh");
    const sel = Selection{ .anchor_row = 0, .anchor_col = 0, .head_row = 1, .head_col = 3, .active = true };
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abcdefgh", selectedText(&t, sel, &buf));
}

test "output escape sequences do not yank a scrolled-back viewport to the bottom" {
    var t = try testTerm(8, 2);
    defer t.deinit();
    t.write("1\r\n2\r\n3\r\n4");
    t.scrollView(2);
    try testing.expectEqual(@as(u32, 2), t.view_offset);
    t.write("\x1b[32mhi\x1b[0m");
    try testing.expectEqual(@as(u32, 2), t.view_offset);
}

test "ASCII fast path matches byte-by-byte parsing across wraps, wide overlaps and escapes" {
    const sample =
        "0123456789abcdefghij\r\n" ++
        "\xe4\xb8\xad\xe6\x96\x87\x1b[2;2HXY\r\n" ++
        "\x1b[?7l0123456789ABCDEF\x1b[?7h\r\n" ++
        "\x1b[31mLong printable ASCII run exceeding sixteen bytes for SIMD!\x1b[0m";

    var fast = try testTerm(12, 6);
    defer fast.deinit();
    fast.write(sample);

    var slow = try testTerm(12, 6);
    defer slow.deinit();
    for (sample) |b| slow.feed(b);

    try testing.expectEqual(slow.cursor_row, fast.cursor_row);
    try testing.expectEqual(slow.cursor_col, fast.cursor_col);
    try testing.expectEqual(slow.wrap_pending, fast.wrap_pending);
    try testing.expectEqual(slow.last_ch, fast.last_ch);
    for (0..slow.rows) |r| {
        const row: u32 = @intCast(r);
        try testing.expectEqual(slow.wrapAt(row).*, fast.wrapAt(row).*);
        for (0..slow.cols) |c| {
            const col: u32 = @intCast(c);
            const a = slow.cellAt(row, col);
            const b = fast.cellAt(row, col);
            try testing.expectEqual(a.ch, b.ch);
            try testing.expect(a.fg.eql(b.fg));
            try testing.expect(a.bg.eql(b.bg));
            try testing.expectEqual(a.attrs, b.attrs);
        }
    }
}

test "DECSCUSR sets cursor shape and blink state" {
    var t = try testTerm(10, 3);
    defer t.deinit();
    try testing.expectEqual(CursorStyle.block, t.cursor_style);
    try testing.expect(!t.cursor_blink);

    t.write("\x1b[6 q");
    try testing.expectEqual(CursorStyle.bar, t.cursor_style);
    try testing.expect(!t.cursor_blink);

    t.write("\x1b[3 q");
    try testing.expectEqual(CursorStyle.underline, t.cursor_style);
    try testing.expect(t.cursor_blink);

    t.write("\x1b[5 q");
    try testing.expectEqual(CursorStyle.bar, t.cursor_style);
    try testing.expect(t.cursor_blink);

    t.write("\x1b[0 q");
    try testing.expectEqual(CursorStyle.block, t.cursor_style);
    try testing.expect(!t.cursor_blink);

    // Other intermediate sequences still do not corrupt state.
    t.write("\x1b[5 q\x1b[!p");
    try testing.expectEqual(CursorStyle.bar, t.cursor_style);

    t.reset();
    try testing.expectEqual(CursorStyle.block, t.cursor_style);
    try testing.expect(!t.cursor_blink);
}

test "SGR 4:x underline styles and SGR 58/59 underline colour keep Cell at 16 bytes" {
    try testing.expectEqual(@as(usize, 16), @sizeOf(Cell));
    var t = try testTerm(12, 2);
    defer t.deinit();

    t.write("\x1b[4:3;58:2::255:85:85mE\x1b[59;4:2mD\x1b[24mN");
    const c0 = t.cellAt(0, 0);
    try testing.expect(c0.attrs.underline);
    try testing.expectEqual(UnderlineStyle.curly, c0.extra.underline_style);
    try testing.expectEqual(@as(u32, 0xFF5555), t.resolveUnderlineColor(c0, &theme.dark, 0x112233));

    const c1 = t.cellAt(0, 1);
    try testing.expect(c1.attrs.underline);
    try testing.expectEqual(UnderlineStyle.double, c1.extra.underline_style);
    try testing.expectEqual(@as(u32, 0x112233), t.resolveUnderlineColor(c1, &theme.dark, 0x112233));

    const c2 = t.cellAt(0, 2);
    try testing.expect(!c2.attrs.underline);
    try testing.expectEqual(UnderlineStyle.none, c2.extra.underline_style);
}

test "OSC 7 decodes file URLs into cwd without allocations" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    t.write("\x1b]7;file://myhost.local/Users/alex/My%20Projects/ztabb\x07");
    try testing.expectEqualStrings("/Users/alex/My Projects/ztabb", t.cwdSlice());

    // Invalid URLs leave the last known cwd intact.
    t.write("\x1b]7;not-a-file-url\x07");
    try testing.expectEqualStrings("/Users/alex/My Projects/ztabb", t.cwdSlice());
}

test "OSC 133 marks prompt rows for prev/next navigation and command completion" {
    var t = try testTerm(12, 3);
    defer t.deinit();

    // Emit three prompts separated by enough output to scroll into history.
    t.write("\x1b]133;A\x07$ one\r\nout1a\r\nout1b\x1b]133;D;0\x07\r\n");
    try testing.expect(t.command_done);
    t.command_done = false;
    t.write("\x1b]133;A\x07$ two\r\nout2a\r\nout2b\r\n");
    t.write("\x1b]133;A\x07$ three");

    try testing.expectEqual(@as(u32, 0), t.view_offset);
    try testing.expect(t.jumpPrevPrompt());
    const first_jump = t.view_offset;
    try testing.expect(first_jump > 0);

    try testing.expect(t.jumpPrevPrompt());
    try testing.expect(t.view_offset > first_jump);

    try testing.expect(t.jumpNextPrompt());
    try testing.expectEqual(first_jump, t.view_offset);

    try testing.expect(t.jumpNextPrompt());
    try testing.expectEqual(@as(u32, 0), t.view_offset);
}

test "zero-alloc scrollback search finds case-insensitive matches and scrolls to them" {
    var t = try testTerm(20, 3);
    defer t.deinit();
    t.write("Error: first\r\nok line\r\nwarning\r\nerror: second\r\nERROR: third");

    const newest = t.searchQuery("error", null);
    try testing.expectEqual(@as(u32, 3), newest.total);
    try testing.expectEqual(@as(u32, 2), newest.current_idx);
    try testing.expect(newest.current != null);

    const first = t.searchQuery("error", 0);
    try testing.expectEqual(@as(u32, 0), first.current_idx);
    try testing.expectEqual(@as(u32, 0), first.current.?.abs_row);
    try testing.expectEqual(@as(u32, 0), first.current.?.start_col);
    try testing.expectEqual(@as(u32, 5), first.current.?.end_col);

    t.scrollToAbsRow(first.current.?.abs_row);
    try testing.expect(t.view_offset > 0);

    const missing = t.searchQuery("nomatch", null);
    try testing.expectEqual(@as(u32, 0), missing.total);
    try testing.expect(missing.current == null);
}

test "smart selection covers double-click word, triple-click wrapped line and rectangular blocks" {
    var t = try testTerm(12, 4);
    defer t.deinit();
    t.write("src/app.zig ok\r\n123456\r\nabcdef");

    var buf: [64]u8 = undefined;
    // Double-click inside `src/app.zig` selects the whole path token.
    const word = wordSelection(&t, 0, 5);
    try testing.expectEqualStrings("src/app.zig", selectedText(&t, word, &buf));

    // Triple-click on row 0 spans across its soft wrap to row 1 (`src/app.zig ok`).
    const line = lineSelection(&t, 0);
    try testing.expectEqualStrings("src/app.zig ok", selectedText(&t, line, &buf));

    // Rectangular Alt+drag selection extracts columns 1..4 across rows 2..3.
    const rect = Selection{
        .anchor_row = 2,
        .anchor_col = 1,
        .head_row = 3,
        .head_col = 4,
        .active = true,
        .rect = true,
    };
    try testing.expectEqualStrings("234\nbcd", selectedText(&t, rect, &buf));
}

test "OSC 8 hyperlinks attach URLs without growing Cell and resolve via urlAt" {
    var t = try testTerm(24, 2);
    defer t.deinit();
    t.write("see \x1b]8;;https://ziglang.org/docs\x07Zig docs\x1b]8;;\x07 now");

    try testing.expectEqual(@as(u16, 0), t.cellAt(0, 0).link_id);
    try testing.expect(t.cellAt(0, 4).link_id != 0);
    try testing.expectEqual(@as(u16, 0), t.cellAt(0, 13).link_id);

    var buf: [256]u8 = undefined;
    const url = urlAt(&t, 0, 5, &buf) orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("https://ziglang.org/docs", url);
    try testing.expect(urlAt(&t, 0, 1, &buf) == null);

    // Unsafe schemes are rejected.
    t.write("\r\n\x1b]8;;javascript:alert(1)\x07bad\x1b]8;;\x07");
    try testing.expectEqual(@as(u16, 0), t.cellAt(1, 0).link_id);
}

test "Kitty keyboard protocol pushes, queries, modifies and pops flags per screen" {
    var t = try testTerm(16, 3);
    defer t.deinit();
    var reply: [64]u8 = undefined;

    try testing.expectEqual(@as(u8, 0), t.kittyFlags());
    t.write("\x1b[>1u\x1b[?u");
    try testing.expectEqual(@as(u8, 1), t.kittyFlags());
    try testing.expectEqualStrings("\x1b[?1u", t.takeReply(&reply));

    t.write("\x1b[=4;2u"); // bitwise OR -> 5
    try testing.expectEqual(@as(u8, 5), t.kittyFlags());

    // Alternate screen gets its own independent stack.
    t.write("\x1b[?1049h");
    try testing.expectEqual(@as(u8, 0), t.kittyFlags());
    t.write("\x1b[>3u");
    try testing.expectEqual(@as(u8, 3), t.kittyFlags());

    t.write("\x1b[?1049l");
    try testing.expectEqual(@as(u8, 5), t.kittyFlags());

    t.write("\x1b[<1u");
    try testing.expectEqual(@as(u8, 0), t.kittyFlags());
}

test "hot path write, search and selection perform zero heap allocations" {
    var t = try Terminal.init(testing.allocator, 80, 24, 64);
    defer {
        t.gpa = testing.allocator;
        t.deinit();
    }
    // Pre-warm scrollback so ring growth is already settled.
    for (0..70) |_| t.write("warmup line\r\n");

    // Swap in a FailingAllocator with fail_index = 0: any heap allocation
    // anywhere in parsing, OSC 7/133, SGR, search or selection will count > 0.
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    t.gpa = fail.allocator();

    const payload =
        "\x1b]0;ztabb\x07" ++
        "\x1b]7;file://host/Users/dev/project\x07" ++
        "\x1b]133;A\x07" ++
        "\x1b[4:3;58:2::255:80:80m$ cargo test --release\x1b[0m\r\n" ++
        "running 128 tests ... ok. 128 passed; 0 failed; finished in 0.04s\r\n" ++
        "\x1b[6 q\x1b[>1u\x1b[?u\x1b[<1u\x1b]133;D;0\x07";
    for (0..32) |_| t.write(payload);

    const summary = t.searchQuery("passed", null);
    try testing.expect(summary.total > 0);
    var out: [256]u8 = undefined;
    const sel = wordSelection(&t, t.absRow(0), 2);
    _ = selectedText(&t, sel, &out);

    try testing.expectEqual(@as(usize, 0), fail.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), fail.allocations);
}

test "CSI Z (CBT) and CSI I (CHT) move cursor across 8-column tab stops" {
    var t = try testTerm(80, 6);
    defer t.deinit();
    var buf: [256]u8 = undefined;

    // Exact pattern from agy's diff renderer: status text ends at col 30,
    // LF LF drops two rows keeping col 30, then CSI 4 Z returns to col 0
    // before writing typed input.
    t.write("012345678901234567890123456789");
    try testing.expectEqual(@as(u32, 30), t.cursor_col);
    t.write("\n\n\x1b[4Zt");
    try testing.expectEqual(@as(u32, 2), t.cursor_row);
    try testing.expectEqual(@as(u32, 1), t.cursor_col);
    try testing.expectEqualStrings("t", rowText(&t, 2, &buf));

    // Single CBT from col 10 lands on stop 8; from stop 8 lands on stop 0.
    t.write("\x1b[1;11H\x1b[Z");
    try testing.expectEqual(@as(u32, 8), t.cursor_col);
    t.write("\x1b[Z");
    try testing.expectEqual(@as(u32, 0), t.cursor_col);
    t.write("\x1b[Z");
    try testing.expectEqual(@as(u32, 0), t.cursor_col);

    // CHT advances by 8-column tab stops and clamps at the right margin.
    t.write("\x1b[3I");
    try testing.expectEqual(@as(u32, 24), t.cursor_col);
    t.write("\x1b[99I");
    try testing.expectEqual(@as(u32, 79), t.cursor_col);

    // CBT + CUF diff patch (from agy streaming redraw) lands on exact column.
    t.write("\x1b[4;69H\x1b[9Z\x1b[10CX");
    try testing.expectEqual(@as(u32, 11), t.cursor_col);
    try testing.expectEqual(@as(u21, 'X'), t.cellAt(3, 10).ch);
}

test "DECRQM reports DEC private mode state including synchronized output" {
    var t = try testTerm(20, 4);
    defer t.deinit();
    var reply: [64]u8 = undefined;

    t.write("\x1b[?2026$p");
    try testing.expectEqualStrings("\x1b[?2026;2$y", t.takeReply(&reply));

    t.write("\x1b[?2026h\x1b[?2026$p");
    try testing.expectEqualStrings("\x1b[?2026;1$y", t.takeReply(&reply));

    t.write("\x1b[?9999$p");
    try testing.expectEqualStrings("\x1b[?9999;0$y", t.takeReply(&reply));
}
