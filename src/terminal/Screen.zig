const std = @import("std");
const assert = std.debug.assert;
const vaxis = @import("vaxis");

const ansi = @import("ansi.zig");
const DoubleMappedRingBuffer = @import("DoubleMappedRingBuffer");
const cbor = @import("cbor");
pub const LineStore = @import("LineStore.zig");

const log = std.log.scoped(.vaxis_terminal);

const Screen = @This();

/// SSO grapheme storage
pub const Grapheme = union(enum) {
    pub const inline_capacity = 22;

    inline_buf: Inline,
    heap: []u8,

    const Inline = struct {
        len: u8,
        buf: [inline_capacity]u8,
    };

    pub const empty: Grapheme = .{ .inline_buf = .{ .len = 0, .buf = undefined } };

    pub fn bytes(self: *const Grapheme) []const u8 {
        return switch (self.*) {
            .inline_buf => |*inl| inl.buf[0..inl.len],
            .heap => |h| h,
        };
    }

    pub fn set(self: *Grapheme, allocator: std.mem.Allocator, data: []const u8) void {
        if (data.len <= inline_capacity) {
            self.deinit(allocator);
            self.* = .{ .inline_buf = .{ .len = @intCast(data.len), .buf = undefined } };
            @memcpy(self.inline_buf.buf[0..data.len], data);
            return;
        }
        const new_buf: ?[]u8 = switch (self.*) {
            .heap => |h| allocator.realloc(h, data.len) catch null,
            .inline_buf => allocator.dupe(u8, data) catch null,
        };
        if (new_buf) |buf| {
            @memcpy(buf, data);
            self.* = .{ .heap = buf };
            return;
        }
        // On OOM keep as much as fits inline, but only whole codepoints
        self.deinit(allocator);
        var n: usize = inline_capacity;
        while (n > 0 and (data[n] & 0xC0) == 0x80) : (n -= 1) {}
        self.* = .{ .inline_buf = .{ .len = @intCast(n), .buf = undefined } };
        @memcpy(self.inline_buf.buf[0..n], data[0..n]);
    }

    pub fn deinit(self: *Grapheme, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .heap => |h| allocator.free(h),
            .inline_buf => {},
        }
        self.* = empty;
    }
};

pub const Cell = struct {
    char: Grapheme = .empty,
    style: vaxis.Style = .{},
    uri: std.ArrayList(u8) = .empty,
    uri_id: std.ArrayList(u8) = .empty,
    width: u8 = 1,

    wrapped: bool = false,

    pub fn erase(self: *Cell, allocator: std.mem.Allocator, bg: vaxis.Color) void {
        self.char.set(allocator, " ");
        self.style = .{};
        self.style.bg = bg;
        self.uri.clearRetainingCapacity();
        self.uri_id.clearRetainingCapacity();
        self.width = 1;
        self.wrapped = false;
    }

    pub fn copyFrom(self: *Cell, allocator: std.mem.Allocator, src: Cell) !void {
        self.char.set(allocator, src.char.bytes());
        self.style = src.style;
        self.uri.clearRetainingCapacity();
        try self.uri.appendSlice(allocator, src.uri.items);
        self.uri_id.clearRetainingCapacity();
        try self.uri_id.appendSlice(allocator, src.uri_id.items);
        self.width = src.width;
        self.wrapped = src.wrapped;
    }
};

pub const CellRing = struct {
    drb: DoubleMappedRingBuffer,
    width: usize,
    rows: usize, // logical height
    cap_rows: usize, // physical capacity: cap_rows*row_bytes is page-sized
    head: usize,

    fn init(width: usize, rows: usize) !CellRing {
        assert(width >= 1 and rows >= 1);
        const row_bytes = width * @sizeOf(Cell);
        const page = std.heap.pageSize();
        const step = page / std.math.gcd(row_bytes, page);
        const cap_rows = ((rows + step - 1) / step) * step;
        return .{
            .drb = try DoubleMappedRingBuffer.init(cap_rows * row_bytes),
            .width = width,
            .rows = rows,
            .cap_rows = cap_rows,
            .head = 0,
        };
    }

    fn deinit(self: *CellRing) void {
        self.drb.deinit();
    }

    fn window(self: *const CellRing) []Cell {
        const row_bytes = self.width * @sizeOf(Cell);
        const bytes = self.drb.slice(self.head * row_bytes, self.rows * row_bytes);
        return @alignCast(std.mem.bytesAsSlice(Cell, bytes));
    }

    fn physical(self: *const CellRing) []Cell {
        return @alignCast(std.mem.bytesAsSlice(Cell, self.drb.data()));
    }

    fn advance(self: *CellRing, n: usize) void {
        self.head = (self.head + (n % self.cap_rows)) % self.cap_rows;
    }
};

pub const Cursor = struct {
    style: vaxis.Style = .{},
    uri: std.ArrayList(u8) = .empty,
    uri_id: std.ArrayList(u8) = .empty,
    col: u16 = 0,
    row: u16 = 0,
    pending_wrap: bool = false,
    shape: vaxis.Cell.CursorShape = .default,
    visible: bool = true,

    pub fn isOutsideScrollingRegion(self: Cursor, sr: ScrollingRegion) bool {
        return self.row < sr.top or
            self.row > sr.bottom or
            self.col < sr.left or
            self.col > sr.right;
    }

    pub fn isInsideScrollingRegion(self: Cursor, sr: ScrollingRegion) bool {
        return !self.isOutsideScrollingRegion(sr);
    }

    pub fn copyFrom(dst: *Cursor, src: Cursor, allocator: std.mem.Allocator) !void {
        dst.style = src.style;
        dst.col = src.col;
        dst.row = src.row;
        dst.pending_wrap = src.pending_wrap;
        dst.shape = src.shape;
        dst.visible = src.visible;
        dst.uri.clearRetainingCapacity();
        try dst.uri.appendSlice(allocator, src.uri.items);
        dst.uri_id.clearRetainingCapacity();
        try dst.uri_id.appendSlice(allocator, src.uri_id.items);
    }
};

/// Semantic prompt marks emitted by the shell via OSC 133
pub const PromptMarkKind = enum { prompt_start, input_start, output_start, output_end };
pub const PromptClick = enum { none, events, keys };

pub const PromptMark = struct {
    kind: PromptMarkKind,
    row: u32,
    col: u16,
    exit_code: ?i32 = null,
    click: PromptClick = .none,
};

pub const ScrollingRegion = struct {
    top: u16,
    bottom: u16,
    left: u16,
    right: u16,

    pub fn contains(self: ScrollingRegion, col: usize, row: usize) bool {
        return col >= self.left and
            col <= self.right and
            row >= self.top and
            row <= self.bottom;
    }
};

allocator: std.mem.Allocator,

width: u16 = 0,
height: u16 = 0,
visible_top: usize = 0,
dropped: usize = 0,
selection: ?*SelectionWatch = null,

scrolling_region: ScrollingRegion,

ring: CellRing = undefined,
buf: []Cell = undefined,

/// older history, as encoded logical lines
cold: ?*LineStore = null,
/// rows at the top of `buf` that are in `cold` already
cold_overlap: usize = 0,

cursor: Cursor = .{},

/// OSC 133 prompt/command markers
prompt_marks: std.ArrayList(PromptMark) = .empty,

/// Kitty keyboard protocol: the currently active progressive-enhancement flags
/// (top of the stack) plus the saved stack below it.
csi_u_flags: vaxis.Key.KittyFlags = @bitCast(@as(u5, 0)),
csi_u_stack: [kitty_stack_max]vaxis.Key.KittyFlags = @splat(@bitCast(@as(u5, 0))),
csi_u_depth: u8 = 0,

pub const kitty_stack_max = 16;

pub const AppState = struct {
    csi_u_flags: vaxis.Key.KittyFlags,
    csi_u_stack: [kitty_stack_max]vaxis.Key.KittyFlags,
    csi_u_depth: u8,
    cursor_style: vaxis.Style,
    cursor_shape: vaxis.Cell.CursorShape,
};

pub fn appState(self: *const Screen) AppState {
    return .{
        .csi_u_flags = self.csi_u_flags,
        .csi_u_stack = self.csi_u_stack,
        .csi_u_depth = self.csi_u_depth,
        .cursor_style = self.cursor.style,
        .cursor_shape = self.cursor.shape,
    };
}

pub fn setAppState(self: *Screen, state: AppState) void {
    self.csi_u_flags = state.csi_u_flags;
    self.csi_u_stack = state.csi_u_stack;
    self.csi_u_depth = state.csi_u_depth;
    self.cursor.style = state.cursor_style;
    self.cursor.shape = state.cursor_shape;
}

/// CSI > flags u - push the given kitty keyboard flags, making them current.
pub fn kittyPush(self: *Screen, flags: vaxis.Key.KittyFlags) void {
    if (self.csi_u_depth < self.csi_u_stack.len) {
        self.csi_u_stack[self.csi_u_depth] = self.csi_u_flags;
        self.csi_u_depth += 1;
    }
    self.csi_u_flags = flags;
}

/// CSI < number u - pop `n` entries, restoring the previous flags (0 if empty).
pub fn kittyPop(self: *Screen, n: usize) void {
    var i: usize = 0;
    while (i < n and self.csi_u_depth > 0) : (i += 1) {
        self.csi_u_depth -= 1;
        self.csi_u_flags = self.csi_u_stack[self.csi_u_depth];
    }
}

/// CSI = flags ; mode u - modify the current flags. mode 3 clears the given
/// bits, mode 2 sets them, any other value replaces the flags outright.
pub fn kittySet(self: *Screen, flags: vaxis.Key.KittyFlags, mode: u8) void {
    const cur: u5 = @bitCast(self.csi_u_flags);
    const f: u5 = @bitCast(flags);
    self.csi_u_flags = @bitCast(switch (mode) {
        3 => cur & ~f,
        2 => cur | f,
        else => f,
    });
}

/// sets each cell to the default cell
pub fn init(alloc: std.mem.Allocator, w: u16, h: u16) !Screen {
    return initScrollback(alloc, w, h, 0);
}

pub fn initScrollback(alloc: std.mem.Allocator, w: u16, visible_h: u16, scrollback: usize) !Screen {
    const total_h: usize = @as(usize, visible_h) + scrollback;
    var screen = Screen{
        .allocator = alloc,
        .ring = try CellRing.init(w, total_h),
        .buf = undefined,
        .scrolling_region = .{
            .top = 0,
            .bottom = visible_h - 1,
            .left = 0,
            .right = w - 1,
        },
        .width = w,
        .height = visible_h,
        .visible_top = 0,
    };
    screen.buf = screen.ring.window();
    for (screen.buf[0 .. @as(usize, visible_h) * w]) |*cell| {
        cell.* = .{};
        cell.char.set(alloc, " ");
    }
    return screen;
}

pub fn deinit(self: *Screen, alloc: std.mem.Allocator) void {
    if (self.width != 0) {
        const total_rows = self.buf.len / self.width;
        const used_rows = @min(self.visible_top + self.height, total_rows);
        self.freeRows(alloc, 0, used_rows);
    }
    self.cursor.uri.deinit(alloc);
    self.cursor.uri_id.deinit(alloc);
    self.prompt_marks.deinit(alloc);
    if (self.cold) |cold| {
        cold.deinit();
        alloc.destroy(cold);
    }

    self.ring.deinit();
}

pub fn createCold(self: *Screen, alloc: std.mem.Allocator, byte_budget: usize) !void {
    const cold = try alloc.create(LineStore);
    errdefer alloc.destroy(cold);
    cold.* = try .init(alloc, byte_budget, self.width);
    self.cold = cold;
}

pub fn takeCold(self: *Screen, from: *Screen) void {
    self.cold = from.cold;
    from.cold = null;
    if (self.cold) |cold| cold.set_cols(self.width);
}

/// a logical line with more rows is stored as more than one cold line
const max_cold_line_rows = 64;

fn evictRow(self: *Screen) error{OutOfMemory}!void {
    const cold = self.cold orelse return;
    if (self.cold_overlap == 0) {
        const last = @min(@max(1, self.visible_top), max_cold_line_rows);
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        const line = self.encodeLine(&text.writer, 0, last) catch return error.OutOfMemory;
        var marks: std.Io.Writer.Allocating = .init(self.allocator);
        defer marks.deinit();
        self.encodeMarks(&marks.writer, line.rows) catch return error.OutOfMemory;
        cold.append(@intCast(line.display_width), text.written(), .{ .bytes = marks.written() }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LineTooLarge, error.InvalidLineStore => {},
        };
        self.cold_overlap = line.rows;
    }
    self.cold_overlap -= 1;
}

/// [[column, kind, exit_code, click_events], ...] for the marks in the first `rows` rows
fn encodeMarks(self: *const Screen, writer: *std.Io.Writer, rows: usize) std.Io.Writer.Error!void {
    var count: usize = 0;
    for (self.prompt_marks.items) |mark| {
        if (mark.row < rows) count += 1;
    }
    try cbor.writeArrayHeader(writer, count);
    for (self.prompt_marks.items) |mark| {
        if (mark.row >= rows) continue;
        try cbor.writeValue(writer, .{ @as(usize, mark.row) * self.width + mark.col, mark.kind, mark.exit_code, mark.click == .events });
    }
}

pub fn copyRowsTo(self: *const Screen, allocator: std.mem.Allocator, dst: *Screen, src_row_: usize, dst_row_: usize, count: usize) void {
    const width = @min(self.width, dst.width);
    for (0..count) |i| {
        const src_row = src_row_ + i;
        const dst_row = dst_row_ + i;
        for (0..width) |col| {
            const cell = &self.buf[src_row * self.width + col];
            const dst_cell = &dst.buf[dst_row * dst.width + col];
            dst_cell.char.set(allocator, cell.char.bytes());
            dst_cell.width = cell.width;
            dst_cell.style = cell.style;
        }
    }
}

/// Copy history rows from `self` into `dst`, which must be a freshly
/// initialised scrollback screen
pub fn copyHistoryTo(self: *Screen, allocator: std.mem.Allocator, dst: *Screen) !void {
    const src_history = self.visible_top;
    const dst_capacity = dst.buf.len / dst.width - dst.height;
    const copy_rows = @min(src_history, dst_capacity);
    if (copy_rows == 0) return;

    dst.visible_top = copy_rows;

    const copy_cols = @min(self.width, dst.width);

    var i: usize = 0;
    while (i < copy_rows) : (i += 1) {
        const src_row = src_history - copy_rows + i;
        const dst_row = i;
        var col: usize = 0;
        while (col < copy_cols) : (col += 1) {
            const src_i = src_row * self.width + col;
            const dst_i = dst_row * dst.width + col;
            try dst.buf[dst_i].copyFrom(allocator, self.buf[src_i]);
        }
        blankRowTail(dst, allocator, dst_row, copy_cols);
    }

    const drop_start: u32 = @intCast(src_history - copy_rows);
    const src_history_u32: u32 = @intCast(src_history);
    try self.transferMarksRange(dst, allocator, drop_start, src_history_u32, 0);
    dst.cold_overlap = self.cold_overlap -| drop_start;
}

fn transferMarksRange(
    self: *const Screen,
    dst: *Screen,
    allocator: std.mem.Allocator,
    src_top: u32,
    src_bot: u32,
    dst_top: u32,
) !void {
    for (self.prompt_marks.items) |mark| {
        if (mark.row < src_top or mark.row >= src_bot) continue;
        try dst.prompt_marks.append(allocator, .{
            .kind = mark.kind,
            .row = (mark.row - src_top) + dst_top,
            .col = mark.col,
            .exit_code = mark.exit_code,
            .click = mark.click,
        });
    }
}

fn freeRows(self: *Screen, allocator: std.mem.Allocator, first: usize, last: usize) void {
    for (self.buf[first * self.width .. last * self.width]) |*cell| {
        cell.char.deinit(allocator);
        cell.uri.deinit(allocator);
        cell.uri_id.deinit(allocator);
        cell.* = .{};
    }
}

fn blankRowTail(dst: *Screen, allocator: std.mem.Allocator, dst_row: usize, from: usize) void {
    const base = dst_row * dst.width;
    var col = from;
    while (col < dst.width) : (col += 1) dst.buf[base + col].erase(allocator, .default);
}

/// Copy the visible viewport from `self` into `dst` for a vertical resize
pub fn copyViewportTo(self: *Screen, allocator: std.mem.Allocator, dst: *Screen) !void {
    const old_h: usize = self.height;
    const new_h: usize = dst.height;
    const copy_cols = @min(self.width, dst.width);
    const old_cursor: usize = self.cursor.row;

    var src_vp_start: usize = 0;
    var new_cursor_row: usize = 0;

    if (new_h >= old_h) {
        const delta = new_h - old_h;
        const pull = @min(delta, dst.visible_top);
        dst.visible_top -= pull;
        src_vp_start = 0;
        new_cursor_row = @min(new_h - 1, pull + old_cursor);
        var vp_row: usize = 0;
        while (vp_row < old_h) : (vp_row += 1) {
            const src_buf_row = self.visible_top + vp_row;
            const dst_buf_row = dst.visible_top + pull + vp_row;
            var col: usize = 0;
            while (col < copy_cols) : (col += 1) {
                const src_i = src_buf_row * self.width + col;
                const dst_i = dst_buf_row * dst.width + col;
                try dst.buf[dst_i].copyFrom(allocator, self.buf[src_i]);
            }
            blankRowTail(dst, allocator, dst_buf_row, copy_cols);
        }
        const src_top: u32 = @intCast(self.visible_top);
        const src_bot: u32 = @intCast(self.visible_top + old_h);
        const dst_top: u32 = @intCast(dst.visible_top + pull);
        try self.transferMarksRange(dst, allocator, src_top, src_bot, dst_top);
    } else {
        const keep_above = @min(old_cursor, new_h - 1);
        src_vp_start = old_cursor - keep_above;
        new_cursor_row = keep_above;

        const dst_capacity = dst.buf.len / dst.width - dst.height;
        const space_in_history = dst_capacity -| dst.visible_top;
        const push = @min(src_vp_start, space_in_history);

        var i: usize = 0;
        while (i < push) : (i += 1) {
            const src_vp_row = src_vp_start - push + i;
            const src_buf_row = self.visible_top + src_vp_row;
            const dst_hist_row = dst.visible_top + i;
            var col: usize = 0;
            while (col < copy_cols) : (col += 1) {
                const src_i = src_buf_row * self.width + col;
                const dst_i = dst_hist_row * dst.width + col;
                try dst.buf[dst_i].copyFrom(allocator, self.buf[src_i]);
            }
            blankRowTail(dst, allocator, dst_hist_row, copy_cols);
        }
        dst.visible_top += push;

        var vp_row: usize = 0;
        while (vp_row < new_h) : (vp_row += 1) {
            const src_buf_row = self.visible_top + src_vp_start + vp_row;
            const dst_buf_row = dst.visible_top + vp_row;
            var col: usize = 0;
            while (col < copy_cols) : (col += 1) {
                const src_i = src_buf_row * self.width + col;
                const dst_i = dst_buf_row * dst.width + col;
                try dst.buf[dst_i].copyFrom(allocator, self.buf[src_i]);
            }
            blankRowTail(dst, allocator, dst_buf_row, copy_cols);
        }

        const src_top: u32 = @intCast(self.visible_top + src_vp_start - push);
        const src_bot: u32 = @intCast(self.visible_top + src_vp_start + new_h);
        const dst_top: u32 = @intCast(dst.visible_top - push);
        try self.transferMarksRange(dst, allocator, src_top, src_bot, dst_top);
    }

    try dst.cursor.copyFrom(self.cursor, allocator);
    dst.cursor.row = @intCast(new_cursor_row);
    dst.scrolling_region.bottom = @intCast(new_h - 1);
    dst.scrolling_region.right = @intCast(dst.width - 1);
}

pub fn resizeVertical(self: *Screen, allocator: std.mem.Allocator, new_h: u16) void {
    if (new_h == self.height) return;
    const old_h: usize = self.height;
    const nh: usize = new_h;
    if (nh > old_h) {
        const delta = nh - old_h;
        const pull = @min(delta, self.hotHistorySize());
        const blank_from = self.visible_top + old_h;
        const blank_count = delta - pull;
        self.visible_top -= pull;
        self.cursor.row = @intCast(@min(nh - 1, pull + @as(usize, self.cursor.row)));
        var i: usize = 0;
        while (i < blank_count) : (i += 1) blankRowTail(self, allocator, blank_from + i, 0);
    } else {
        const keep_above = @min(@as(usize, self.cursor.row), nh - 1);
        const src_vp_start = @as(usize, self.cursor.row) - keep_above;
        if (src_vp_start + nh < old_h) self.invalidateSelectionRows(src_vp_start + nh, old_h - 1);
        self.freeRows(allocator, self.visible_top + src_vp_start + nh, self.visible_top + old_h);
        self.visible_top += src_vp_start;
        self.cursor.row = @intCast(keep_above);
    }
    self.height = new_h;
    self.scrolling_region = .{ .top = 0, .bottom = new_h - 1, .left = 0, .right = self.width - 1 };
}

pub fn readCell(self: *Screen, col: usize, row: usize) ?vaxis.Cell {
    if (self.width < col) {
        // column out of bounds
        return null;
    }
    if (self.height < row) {
        // height out of bounds
        return null;
    }
    const i = self.rowIndex(row, col);
    assert(i < self.buf.len);
    const cell = &self.buf[i];
    return .{
        .char = .{ .grapheme = cell.char.bytes(), .width = cell.width },
        .style = cell.style,
    };
}

/// returns true if the current cursor position is within the scrolling region
pub fn withinScrollingRegion(self: Screen) bool {
    return self.scrolling_region.contains(self.cursor.col, self.cursor.row);
}

/// absolute buffer index for (row, col) in the visible viewport
inline fn rowIndex(self: *const Screen, row: usize, col: usize) usize {
    return (self.visible_top + row) * self.width + col;
}

/// history lines available above the current viewport
pub fn historySize(self: *const Screen) usize {
    return self.hotHistorySize() + self.coldRows();
}

/// history rows that are in `buf` only
pub fn hotHistorySize(self: *const Screen) usize {
    return self.visible_top - self.cold_overlap;
}

pub const RowRange = struct { first: usize, last: usize };

/// the rows of the embedding widget's selection, kept by the Terminal
pub const SelectionWatch = struct {
    /// rows as selectionRow counts them, null if there is no selection
    range: ?RowRange = null,
    /// bumped when the selection is no longer valid
    gen: std.atomic.Value(usize) = .init(0),
    /// rows the selection moved down (up if negative) with scrolls of the scrolling region
    shift: std.atomic.Value(isize) = .init(0),

    pub fn invalidate(self: *SelectionWatch) void {
        self.range = null;
        _ = self.gen.fetchAdd(1, .release);
    }
};

/// the number of visible `row` counted from the first row ever, including dropped rows
fn selectionRow(self: *const Screen, row: usize) usize {
    const dropped = if (self.cold) |cold| cold.dropped_rows else self.dropped;
    return self.coldRows() + self.visible_top + row -| self.cold_overlap + dropped;
}

/// invalidate the selection if it overlaps visible rows `first` to `last`
pub fn invalidateSelectionRows(self: *Screen, first: usize, last: usize) void {
    const watch = self.selection orelse return;
    const range = watch.range orelse return;
    if (self.selectionRow(first) <= range.last and self.selectionRow(last) >= range.first)
        watch.invalidate();
}

/// visible rows `top` to `bottom` moved down by `delta` rows (up if negative)
fn moveSelection(self: *Screen, top: usize, bottom: usize, delta: isize) void {
    const watch = self.selection orelse return;
    const range = watch.range orelse return;
    const region_first = self.selectionRow(top);
    const region_last = self.selectionRow(bottom);
    if (range.last < region_first or range.first > region_last) return;
    const full_width = self.scrolling_region.left == 0 and self.scrolling_region.right == self.width - 1;
    if (!full_width or range.first < region_first or range.last > region_last) return watch.invalidate();
    const first = @as(isize, @intCast(range.first)) + delta;
    const last = @as(isize, @intCast(range.last)) + delta;
    if (first < region_first or last > region_last) return watch.invalidate();
    watch.range = .{ .first = @intCast(first), .last = @intCast(last) };
    _ = watch.shift.fetchAdd(delta, .release);
}

/// the lines from the cursor row to the bottom of the scrolling region moved
/// down by `delta` rows (up if negative). From the top of the region that is a
/// scroll, which the selection follows. Below it the selection is invalidated.
fn linesMoved(self: *Screen, delta: isize) void {
    const bottom = self.scrolling_region.bottom;
    if (self.cursor.row == self.scrolling_region.top)
        self.moveSelection(self.cursor.row, bottom, delta)
    else
        self.invalidateSelectionRows(self.cursor.row, bottom);
}

pub fn coldRows(self: *const Screen) usize {
    const cold = self.cold orelse return 0;
    return cold.total_rows() catch 0;
}

pub fn addPromptMark(
    self: *Screen,
    allocator: std.mem.Allocator,
    kind: PromptMarkKind,
    exit_code: ?i32,
    click: PromptClick,
) !void {
    const row: u32 = @intCast(self.visible_top + self.cursor.row);
    const col: u16 = self.cursor.col;
    // shells pad a partial last output line with spaces until it wraps (because! yEaH!)
    if (kind == .prompt_start and col == 0 and row > 0 and self.width > 0)
        self.buf[row * self.width - 1].wrapped = false;
    if (self.prompt_marks.items.len > 0) {
        const last = self.prompt_marks.items[self.prompt_marks.items.len - 1];
        if (last.kind == kind and last.row == row and last.col == col) return;
    }
    try self.prompt_marks.append(allocator, .{
        .kind = kind,
        .row = row,
        .col = col,
        .exit_code = exit_code,
        .click = click,
    });
}

pub const ShellState = union(enum) {
    at_prompt: struct { last_exit_code: ?i32 = null },
    at_prompt_with_input: struct { last_exit_code: ?i32 = null },
    running,
};

pub fn shellState(self: *const Screen) ShellState {
    if (self.prompt_marks.items.len == 0) return .running;
    const last = self.prompt_marks.items[self.prompt_marks.items.len - 1];
    return switch (last.kind) {
        .prompt_start => .{ .at_prompt = .{
            .last_exit_code = self.lastExitCode(),
        } },
        .input_start => .{ .at_prompt_with_input = .{
            .last_exit_code = self.lastExitCode(),
        } },
        .output_start => .running,
        .output_end => .{ .at_prompt = .{
            .last_exit_code = last.exit_code,
        } },
    };
}

pub const CurrentPrompt = struct {
    start: PromptMark,
    input: ?PromptMark = null,
};

pub fn currentPrompt(self: *const Screen) ?CurrentPrompt {
    var input: ?PromptMark = null;
    var i: usize = self.prompt_marks.items.len;
    while (i > 0) {
        i -= 1;
        const m = self.prompt_marks.items[i];
        switch (m.kind) {
            .input_start => if (input == null) {
                input = m;
            },
            .prompt_start => return .{ .start = m, .input = input },
            .output_start, .output_end => return null,
        }
    }
    return null;
}

pub fn promptClickMove(self: *const Screen, input: ?PromptMark, row: usize, col: usize) ?i32 {
    if (self.width == 0) return null;
    const cursor_row = self.visible_top + self.cursor.row;
    var first = cursor_row;
    while (first > 0 and self.rowWrapped(first - 1)) first -= 1;
    var last = cursor_row;
    while (last + 1 < self.buf.len / self.width and self.rowWrapped(last)) last += 1;
    const click_row = self.visible_top + row;
    if (click_row < first or click_row > last) return null;

    const cursor_col: usize = if (self.cursor.pending_wrap) self.width else self.cursor.col;
    const cursor = self.lineCharIndex(first, cursor_row, cursor_col);
    var target = self.lineCharIndex(first, click_row, col);
    if (input) |m| if (m.row >= first and m.row <= last) {
        target = @max(target, self.lineCharIndex(first, m.row, m.col));
    };
    const end = self.lineCharIndex(first, last, self.rowContentEnd(last));
    target = @min(target, @max(end, cursor));
    return @as(i32, @intCast(target)) - @as(i32, @intCast(cursor));
}

fn lineCharIndex(self: *const Screen, first_row: usize, row: usize, col: usize) usize {
    var n: usize = 0;
    var r = first_row;
    var c: usize = 0;
    while (r < row or (r == row and c < col)) {
        const w: usize = @max(1, self.buf[r * self.width + c].width);
        if (r == row and c + w > col) break;
        n += 1;
        c += w;
        if (c >= self.width) {
            c = 0;
            r += 1;
        }
    }
    return n;
}

fn lastExitCode(self: *const Screen) ?i32 {
    var i: usize = self.prompt_marks.items.len;
    while (i > 0) {
        i -= 1;
        const m = self.prompt_marks.items[i];
        switch (m.kind) {
            .output_end => return m.exit_code,
            .output_start => return null,
            else => {},
        }
    }
    return null;
}

pub fn commandTopRow(self: *const Screen, mark_row: u32) u32 {
    return if (self.rowIsBlank(mark_row)) mark_row + 1 else mark_row;
}

pub fn rowIsBlank(self: *const Screen, row: usize) bool {
    if (self.width == 0) return true;
    const total_rows = self.buf.len / self.width;
    if (row >= total_rows) return true;
    const row_base = row * self.width;
    for (self.buf[row_base .. row_base + self.width]) |*cell| {
        for (cell.char.bytes()) |b| if (b != ' ') return false;
    }
    return true;
}

fn shiftMarksUp(self: *Screen, top: u32, bottom: u32, n: u32) void {
    if (n == 0 or top > bottom) return;
    var dst: usize = 0;
    for (self.prompt_marks.items) |mark| {
        var shifted = mark;
        if (shifted.row >= top and shifted.row < top + n) continue;
        if (shifted.row >= top + n and shifted.row <= bottom) shifted.row -= n;
        self.prompt_marks.items[dst] = shifted;
        dst += 1;
    }
    self.prompt_marks.shrinkRetainingCapacity(dst);
}

fn markKey(row: usize, col: usize) u64 {
    return (@as(u64, @intCast(row)) << 16) | @as(u64, @intCast(col));
}

fn collapseMarks(self: *Screen, at_row: usize, at_col: usize, through_row: usize, through_col: usize) void {
    const marks = self.prompt_marks.items;
    const at = markKey(at_row, at_col);
    const through = markKey(through_row, through_col);
    var first: usize = 0;
    while (first < marks.len and markKey(marks[first].row, marks[first].col) < at) first += 1;
    var end = first;
    var moved = false;
    while (end < marks.len and markKey(marks[end].row, marks[end].col) <= through) : (end += 1) {
        if (markKey(marks[end].row, marks[end].col) == at) continue;
        marks[end].row = @intCast(at_row);
        marks[end].col = @intCast(at_col);
        moved = true;
    }
    if (!moved) return;

    var output: ?usize = null;
    var prompt: ?usize = null;
    var input: ?usize = null;
    for (marks[first..end], first..) |mark, i| switch (mark.kind) {
        .output_start, .output_end => output = i,
        .prompt_start => prompt = i,
        .input_start => input = i,
    };
    if (prompt) |p| if (output) |o| if (p < o) {
        prompt = null;
    };
    if (input) |i| if ((output != null and i < output.?) or (prompt != null and i < prompt.?)) {
        input = null;
    };
    var keep: [3]PromptMark = undefined;
    var n: usize = 0;
    for ([_]?usize{ output, prompt, input }) |idx| if (idx) |i| {
        keep[n] = marks[i];
        n += 1;
    };
    self.prompt_marks.replaceRangeAssumeCapacity(first, end - first, keep[0..n]);
}

fn shiftMarksDown(self: *Screen, top: u32, bottom: u32, n: u32) void {
    if (n == 0 or top > bottom) return;
    var i: usize = 0;
    while (i < self.prompt_marks.items.len) {
        const r = self.prompt_marks.items[i].row;
        if (r >= top and r <= bottom and r + n > bottom) {
            _ = self.prompt_marks.orderedRemove(i);
        } else if (r >= top and r <= bottom) {
            self.prompt_marks.items[i].row = r + n;
            i += 1;
        } else {
            i += 1;
        }
    }
}

/// Append the trimmed plain-text contents of `row` of `self.buf` to `out`,
/// where `row` is an absolute index in `self.buf` (0 is the oldest history
/// row, `visible_top + height` is one past the bottom of the viewport).
/// Trailing space cells are dropped. If `col_at_byte` is non-null, it is
/// populated so that `col_at_byte[i]` is the display column of byte `i` in
/// `out`, with the final entry equal to `self.width` (the column past the
/// last cell).
pub fn extractRowText(
    self: *const Screen,
    allocator: std.mem.Allocator,
    row: usize,
    out: *std.ArrayList(u8),
    col_at_byte: ?*std.ArrayList(u16),
) !void {
    if (self.width == 0) return;
    const total_rows = self.buf.len / self.width;
    if (row >= total_rows) return;
    const row_base = row * self.width;
    const start_len = out.items.len;
    var col: u16 = 0;
    while (col < self.width) {
        const cell = &self.buf[row_base + col];
        const cell_bytes = cell.char.bytes();
        if (cell_bytes.len == 0) {
            try out.append(allocator, ' ');
            if (col_at_byte) |m| try m.append(allocator, col);
            col += 1;
        } else {
            for (cell_bytes) |b| {
                try out.append(allocator, b);
                if (col_at_byte) |m| try m.append(allocator, col);
            }
            col += @max(1, cell.width);
        }
    }
    while (out.items.len > start_len and out.items[out.items.len - 1] == ' ') {
        out.items.len -= 1;
        if (col_at_byte) |m| m.items.len -= 1;
        col -= 1;
    }
    if (col_at_byte) |m| try m.append(allocator, col);
}

pub fn contentRows(self: *const Screen) usize {
    if (self.width == 0) return 0;
    return @min(self.buf.len / self.width, self.visible_top + @as(usize, self.cursor.row) + 1);
}

pub fn rowWrapped(self: *const Screen, row: usize) bool {
    if (self.width == 0) return false;
    return self.buf[row * self.width + self.width - 1].wrapped;
}

pub fn rowContentEnd(self: *const Screen, row: usize) usize {
    if (self.width == 0) return 0;
    const cells = self.buf[row * self.width ..][0..self.width];
    if (cells[self.width - 1].wrapped) return self.width;
    var end: usize = self.width;
    while (end > 0 and isBlankCell(&cells[end - 1])) end -= 1;
    return end;
}

pub fn extractRangeText(
    self: *const Screen,
    allocator: std.mem.Allocator,
    first: usize,
    last_: usize,
    out: *std.ArrayList(u8),
) !void {
    if (self.width == 0) return;
    const last = @min(last_, self.buf.len / self.width);
    var row = first;
    while (row < last) : (row += 1) {
        const cells = self.buf[row * self.width ..][0..self.width];
        const end = self.rowContentEnd(row);
        var col: usize = 0;
        while (col < end) {
            const cell = &cells[col];
            const bytes = cell.char.bytes();
            try out.appendSlice(allocator, if (bytes.len == 0) " " else bytes);
            col += @max(1, cell.width);
        }
        if (!self.rowWrapped(row) and row + 1 < last) try out.append(allocator, '\n');
    }
}

pub fn encodeRows(self: *const Screen, writer: *std.Io.Writer, first: usize, last_: usize) std.Io.Writer.Error!void {
    if (self.width == 0) return;
    const last = @min(last_, self.buf.len / self.width);
    var style: vaxis.Style = .{};
    var uri: []const u8 = "";
    var uri_id: []const u8 = "";
    var mark_idx: usize = 0;
    while (mark_idx < self.prompt_marks.items.len and self.prompt_marks.items[mark_idx].row < first) mark_idx += 1;

    var row = first;
    while (row < last) : (row += 1) {
        const wrapped = self.rowWrapped(row);
        const col = try self.encodeRowCells(writer, row, 0, self.rowContentEnd(row), &style, &uri, &uri_id, &mark_idx);
        try self.encodeRowMarks(writer, row, col, &style, &mark_idx);
        if (!wrapped and row + 1 < last) {
            if (!std.meta.eql(style, vaxis.Style{})) {
                try writer.writeAll("\x1b[0m");
                style = .{};
            }
            try writer.writeAll("\r\n");
        }
    }
    if (!std.meta.eql(style, vaxis.Style{})) try writer.writeAll("\x1b[0m");
    if (uri.len > 0) try writeHyperlink(writer, "", "");
}

pub const CellPosition = struct {
    row: usize,
    col: usize,
};

pub fn encodeRowsUntil(self: *const Screen, writer: *std.Io.Writer, first: usize, end: CellPosition) std.Io.Writer.Error!void {
    if (self.width == 0 or end.row >= self.buf.len / self.width) return;
    if (end.row > first) {
        try self.encodeRows(writer, first, end.row);
        if (!self.rowWrapped(end.row - 1)) try writer.writeAll("\r\n");
    }
    var style: vaxis.Style = .{};
    var uri: []const u8 = "";
    var uri_id: []const u8 = "";
    var mark_idx: usize = 0;
    while (mark_idx < self.prompt_marks.items.len and self.prompt_marks.items[mark_idx].row < end.row) mark_idx += 1;
    _ = try self.encodeRowCells(writer, end.row, 0, @min(end.col, self.width), &style, &uri, &uri_id, &mark_idx);
    if (!std.meta.eql(style, vaxis.Style{})) try writer.writeAll("\x1b[0m");
    if (uri.len > 0) try writeHyperlink(writer, "", "");
}

pub fn encodeRowFrom(self: *const Screen, writer: *std.Io.Writer, start: CellPosition) std.Io.Writer.Error!void {
    if (self.width == 0 or start.row >= self.buf.len / self.width) return;
    var style: vaxis.Style = .{};
    var uri: []const u8 = "";
    var uri_id: []const u8 = "";
    var mark_idx: usize = 0;
    while (mark_idx < self.prompt_marks.items.len) : (mark_idx += 1) {
        const mark = self.prompt_marks.items[mark_idx];
        if (mark.row > start.row or (mark.row == start.row and mark.col >= start.col)) break;
    }
    const col = try self.encodeRowCells(writer, start.row, start.col, @max(start.col, self.rowContentEnd(start.row)), &style, &uri, &uri_id, &mark_idx);
    try self.encodeRowMarks(writer, start.row, col, &style, &mark_idx);
    if (!std.meta.eql(style, vaxis.Style{})) try writer.writeAll("\x1b[0m");
    if (uri.len > 0) try writeHyperlink(writer, "", "");
}

fn encodeRowMarks(self: *const Screen, writer: *std.Io.Writer, row: usize, col_: usize, style: *vaxis.Style, mark_idx: *usize) std.Io.Writer.Error!void {
    var col = col_;
    while (mark_idx.* < self.prompt_marks.items.len and self.prompt_marks.items[mark_idx.*].row == row) {
        const mark = self.prompt_marks.items[mark_idx.*];
        if (mark.col > col) {
            if (!std.meta.eql(style.*, vaxis.Style{})) {
                try writer.writeAll("\x1b[0m");
                style.* = .{};
            }
            try writer.splatByteAll(' ', mark.col - col);
            col = mark.col;
        }
        mark_idx.* = try self.writeMarks(writer, mark_idx.*, row, col);
    }
}

fn encodeRowCells(
    self: *const Screen,
    writer: *std.Io.Writer,
    row: usize,
    start: usize,
    end: usize,
    style: *vaxis.Style,
    uri: *[]const u8,
    uri_id: *[]const u8,
    mark_idx: ?*usize,
) std.Io.Writer.Error!usize {
    const cells = self.buf[row * self.width ..][0..self.width];
    var col: usize = start;
    while (col < end) {
        if (mark_idx) |idx| idx.* = try self.writeMarks(writer, idx.*, row, col);
        const cell = &cells[col];
        if (!std.meta.eql(style.*, cell.style)) {
            try writeSgr(writer, cell.style);
            style.* = cell.style;
        }
        if (!std.mem.eql(u8, uri.*, cell.uri.items) or !std.mem.eql(u8, uri_id.*, cell.uri_id.items)) {
            try writeHyperlink(writer, cell.uri.items, cell.uri_id.items);
            uri.* = cell.uri.items;
            uri_id.* = cell.uri_id.items;
        }
        const bytes = cell.char.bytes();
        try writer.writeAll(if (bytes.len == 0) " " else bytes);
        col += @max(1, cell.width);
    }
    return col;
}

pub const EncodedLine = struct {
    rows: usize,
    display_width: usize,
};

/// encode the logical line that starts at row `first`, without prompt marks
pub fn encodeLine(self: *const Screen, writer: *std.Io.Writer, first: usize, last_: usize) std.Io.Writer.Error!EncodedLine {
    if (self.width == 0) return .{ .rows = 0, .display_width = 0 };
    const last = @min(last_, self.buf.len / self.width);
    var style: vaxis.Style = .{};
    var uri: []const u8 = "";
    var uri_id: []const u8 = "";
    var display_width: usize = 0;
    var row = first;
    while (row < last) {
        const col = try self.encodeRowCells(writer, row, 0, self.rowContentEnd(row), &style, &uri, &uri_id, null);
        const wrapped = self.rowWrapped(row);
        row += 1;
        display_width += if (wrapped and row < last) self.width else col;
        if (!wrapped) break;
    }
    if (!std.meta.eql(style, vaxis.Style{})) try writer.writeAll("\x1b[0m");
    if (uri.len > 0) try writeHyperlink(writer, "", "");
    return .{ .rows = row - first, .display_width = display_width };
}

fn isBlankCell(cell: *const Cell) bool {
    const bytes = cell.char.bytes();
    return (bytes.len == 0 or std.mem.eql(u8, bytes, " ")) and
        std.meta.eql(cell.style, vaxis.Style{}) and
        cell.uri.items.len == 0;
}

fn writeMarks(self: *const Screen, writer: *std.Io.Writer, mark_idx_: usize, row: usize, col: usize) std.Io.Writer.Error!usize {
    var mark_idx = mark_idx_;
    while (mark_idx < self.prompt_marks.items.len) : (mark_idx += 1) {
        const mark = self.prompt_marks.items[mark_idx];
        if (mark.row != row or mark.col > col) break;
        switch (mark.kind) {
            .prompt_start => try writer.writeAll(switch (mark.click) {
                .none => "\x1b]133;A\x1b\\",
                .events => "\x1b]133;A;click_events=1\x1b\\",
                .keys => "\x1b]133;A;cl=line\x1b\\",
            }),
            .input_start => try writer.writeAll("\x1b]133;B\x1b\\"),
            .output_start => try writer.writeAll("\x1b]133;C\x1b\\"),
            .output_end => if (mark.exit_code) |code|
                try writer.print("\x1b]133;D;{d}\x1b\\", .{code})
            else
                try writer.writeAll("\x1b]133;D\x1b\\"),
        }
    }
    return mark_idx;
}

fn writeSgr(writer: *std.Io.Writer, style: vaxis.Style) std.Io.Writer.Error!void {
    try writer.writeAll("\x1b[0");
    if (style.bold) try writer.writeAll(";1");
    if (style.dim) try writer.writeAll(";2");
    if (style.italic) try writer.writeAll(";3");
    if (style.ul_style != .off) try writer.print(";4:{d}", .{@backingInt(style.ul_style)});
    if (style.blink) try writer.writeAll(";5");
    if (style.reverse) try writer.writeAll(";7");
    if (style.invisible) try writer.writeAll(";8");
    if (style.strikethrough) try writer.writeAll(";9");
    try writeSgrColor(writer, style.fg, 30, 90, 38);
    try writeSgrColor(writer, style.bg, 40, 100, 48);
    switch (style.ul) {
        .default => {},
        .index => |i| try writer.print(";58;5;{d}", .{i}),
        .rgb => |c| try writer.print(";58;2;{d};{d};{d}", .{ c[0], c[1], c[2] }),
    }
    try writer.writeByte('m');
}

fn writeSgrColor(writer: *std.Io.Writer, color: vaxis.Color, base: u8, bright: u8, extended: u8) std.Io.Writer.Error!void {
    switch (color) {
        .default => {},
        .index => |i| if (i < 8)
            try writer.print(";{d}", .{base + i})
        else if (i < 16)
            try writer.print(";{d}", .{bright + i - 8})
        else
            try writer.print(";{d};5;{d}", .{ extended, i }),
        .rgb => |c| try writer.print(";{d};2;{d};{d};{d}", .{ extended, c[0], c[1], c[2] }),
    }
}

fn writeHyperlink(writer: *std.Io.Writer, uri: []const u8, uri_id: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll("\x1b]8;");
    if (uri_id.len > 0) try writer.print("id={s}", .{uri_id});
    try writer.print(";{s}\x1b\\", .{uri});
}

pub fn print(
    self: *Screen,
    grapheme: []const u8,
    width: u8,
    wrap: bool,
    insert: bool,
) !void {
    if (self.cursor.pending_wrap) {
        const last = self.rowIndex(self.cursor.row, self.width - 1);
        if (last < self.buf.len) self.buf[last].wrapped = true;
        self.cursor.col = self.scrolling_region.left;
        try self.index();
    }
    if (self.cursor.col >= self.width) return;
    if (self.cursor.row >= self.height) return;
    if (insert and width > 0) try self.insertCharacters(width);
    const col = self.cursor.col;
    const row = self.cursor.row;

    const i = self.rowIndex(row, col);
    assert(i < self.buf.len);
    self.buf[i].char.set(self.allocator, grapheme);
    if (self.cursor.uri.items.len > 0 or self.buf[i].uri.items.len > 0) {
        self.buf[i].uri.clearRetainingCapacity();
        self.buf[i].uri.appendSlice(self.allocator, self.cursor.uri.items) catch {
            log.warn("couldn't write uri", .{});
        };
        self.buf[i].uri_id.clearRetainingCapacity();
        self.buf[i].uri_id.appendSlice(self.allocator, self.cursor.uri_id.items) catch {
            log.warn("couldn't write uri_id", .{});
        };
    }
    self.buf[i].style = self.cursor.style;
    self.buf[i].width = width;
    self.buf[i].wrapped = false;

    if (wrap and self.cursor.col >= self.width - 1) self.cursor.pending_wrap = true;
    self.cursor.col +|= width;
}

/// IND
pub fn index(self: *Screen) !void {
    self.cursor.pending_wrap = false;

    if (self.cursor.isOutsideScrollingRegion(self.scrolling_region)) {
        // Outside, we just move cursor down one
        self.cursor.row = @min(self.height - 1, self.cursor.row + 1);
        return;
    }
    // We are inside the scrolling region
    if (self.cursor.row == self.scrolling_region.bottom) {
        const full_screen = self.scrolling_region.top == 0 and
            self.scrolling_region.bottom == self.height - 1 and
            self.scrolling_region.left == 0 and
            self.scrolling_region.right == self.width - 1;
        const total_rows = self.buf.len / self.width;
        if (full_screen) {
            if (self.visible_top + self.height < total_rows) {
                // history is growing
                self.visible_top += 1;
            } else {
                // scrollback is full
                try self.evictRow();
                self.freeRows(self.allocator, 0, 1);
                self.ring.advance(1);
                self.buf = self.ring.window();
                self.shiftMarksUp(0, @intCast(total_rows - 1), 1);
                self.dropped += 1;
            }
            // recycled bottom row is stale
            const new_bottom = self.rowIndex(self.height - 1, 0);
            for (self.buf[new_bottom .. new_bottom + self.width]) |*cell| {
                cell.erase(self.allocator, self.cursor.style.bg);
            }
        } else {
            try self.scrollUp(1);
        }
        return;
    }
    self.cursor.row += 1;
}

pub fn sgr(self: *Screen, seq: ansi.CSI) void {
    if (seq.params.len == 0) {
        self.cursor.style = .{};
        return;
    }

    var iter = seq.iterator(u8);
    while (iter.next()) |ps| {
        switch (ps) {
            0 => self.cursor.style = .{},
            1 => self.cursor.style.bold = true,
            2 => self.cursor.style.dim = true,
            3 => self.cursor.style.italic = true,
            4 => {
                const kind: vaxis.Style.Underline = if (iter.next_is_sub) blk: {
                    const v = iter.next() orelse 1;
                    break :blk if (v <= @backingInt(vaxis.Style.Underline.dashed))
                        @fromBackingInt(@intCast(v))
                    else
                        .single;
                } else .single;
                self.cursor.style.ul_style = kind;
            },
            5 => self.cursor.style.blink = true,
            7 => self.cursor.style.reverse = true,
            8 => self.cursor.style.invisible = true,
            9 => self.cursor.style.strikethrough = true,
            21 => self.cursor.style.ul_style = .double,
            22 => {
                self.cursor.style.bold = false;
                self.cursor.style.dim = false;
            },
            23 => self.cursor.style.italic = false,
            24 => self.cursor.style.ul_style = .off,
            25 => self.cursor.style.blink = false,
            27 => self.cursor.style.reverse = false,
            28 => self.cursor.style.invisible = false,
            29 => self.cursor.style.strikethrough = false,
            30...37 => self.cursor.style.fg = .{ .index = ps - 30 },
            38 => {
                // must have another parameter
                const kind = iter.next() orelse return;
                switch (kind) {
                    2 => { // rgb
                        const r = r: {
                            // First param can be empty
                            var ps_r = iter.next() orelse return;
                            if (iter.is_empty)
                                ps_r = iter.next() orelse return;
                            break :r ps_r;
                        };
                        const g = iter.next() orelse return;
                        const b = iter.next() orelse return;
                        self.cursor.style.fg = .{ .rgb = .{ r, g, b } };
                    },
                    5 => {
                        const idx = iter.next() orelse return;
                        self.cursor.style.fg = .{ .index = idx };
                    }, // index
                    else => return,
                }
            },
            39 => self.cursor.style.fg = .default,
            40...47 => self.cursor.style.bg = .{ .index = ps - 40 },
            48 => {
                // must have another parameter
                const kind = iter.next() orelse return;
                switch (kind) {
                    2 => { // rgb
                        const r = r: {
                            // First param can be empty
                            var ps_r = iter.next() orelse return;
                            if (iter.is_empty)
                                ps_r = iter.next() orelse return;
                            break :r ps_r;
                        };
                        const g = iter.next() orelse return;
                        const b = iter.next() orelse return;
                        self.cursor.style.bg = .{ .rgb = .{ r, g, b } };
                    },
                    5 => {
                        const idx = iter.next() orelse return;
                        self.cursor.style.bg = .{ .index = idx };
                    }, // index
                    else => return,
                }
            },
            49 => self.cursor.style.bg = .default,
            58 => {
                // Set underline colour. Same encoding as SGR 38/48.
                const kind = iter.next() orelse return;
                switch (kind) {
                    2 => { // rgb
                        const r = r: {
                            // First param can be an empty colour-space id.
                            var ps_r = iter.next() orelse return;
                            if (iter.is_empty)
                                ps_r = iter.next() orelse return;
                            break :r ps_r;
                        };
                        const g = iter.next() orelse return;
                        const b = iter.next() orelse return;
                        self.cursor.style.ul = .{ .rgb = .{ r, g, b } };
                    },
                    5 => {
                        const idx = iter.next() orelse return;
                        self.cursor.style.ul = .{ .index = idx };
                    }, // index
                    else => return,
                }
            },
            59 => self.cursor.style.ul = .default,
            90...97 => self.cursor.style.fg = .{ .index = ps - 90 + 8 },
            100...107 => self.cursor.style.bg = .{ .index = ps - 100 + 8 },
            else => continue,
        }
    }
}

pub fn cursorUp(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.row = @max(
            self.cursor.row -| n,
            self.scrolling_region.top,
        )
    else
        self.cursor.row -|= n;
}

pub fn cursorLeft(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.col = @max(
            self.cursor.col -| n,
            self.scrolling_region.left,
        )
    else
        self.cursor.col = self.cursor.col -| n;
}

pub fn cursorRight(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.col = @min(
            self.cursor.col +| n,
            self.scrolling_region.right,
        )
    else
        self.cursor.col = @min(
            self.cursor.col +| n,
            self.width -| 1,
        );
}

pub fn cursorDown(self: *Screen, n: usize) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.row = @min(
            self.scrolling_region.bottom,
            self.cursor.row +| n,
        )
    else
        self.cursor.row = @min(
            self.height -| 1,
            self.cursor.row +| n,
        );
}

/// ECH - erase `n` characters starting at the cursor, without moving it.
/// Erasing stops at the end of the line; it never runs on into the next row.
pub fn eraseCharacters(self: *Screen, n: usize) void {
    self.cursor.pending_wrap = false;
    const start = self.rowIndex(self.cursor.row, self.cursor.col);
    const end = self.rowIndex(self.cursor.row, @min(self.cursor.col +| n, self.width));
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseRight(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const start = self.rowIndex(self.cursor.row, self.cursor.col);
    const end = self.rowIndex(self.cursor.row, self.width);
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseLeft(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const start = self.rowIndex(self.cursor.row, 0);
    const end = self.rowIndex(self.cursor.row, @min(self.cursor.col +| 1, self.width));
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseLine(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const start = self.rowIndex(self.cursor.row, 0);
    const end = self.rowIndex(self.cursor.row, self.width);
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

/// delete n lines at the cursor, pulling up the lines below it in the scrolling region
pub fn deleteLine(self: *Screen, n: usize) !void {
    if (n == 0) return;

    // Don't delete if outside scroll region
    if (!self.withinScrollingRegion()) return;

    self.cursor.pending_wrap = false;

    // Number of rows from here to bottom of scroll region or n
    const cnt = @min(self.scrolling_region.bottom - self.cursor.row + 1, n);
    const stride = (self.width) * cnt;

    var row: usize = self.cursor.row;
    while (row <= self.scrolling_region.bottom) : (row += 1) {
        var col: usize = self.scrolling_region.left;
        while (col <= self.scrolling_region.right) : (col += 1) {
            const i = self.rowIndex(row, col);
            if (row + cnt > self.scrolling_region.bottom)
                self.buf[i].erase(self.allocator, self.cursor.style.bg)
            else
                try self.buf[i].copyFrom(self.allocator, self.buf[i + stride]);
        }
    }

    const sr_top: u32 = @intCast(self.visible_top + self.cursor.row);
    const sr_bottom: u32 = @intCast(self.visible_top + self.scrolling_region.bottom);
    self.shiftMarksUp(sr_top, sr_bottom, @intCast(cnt));
    self.linesMoved(-@as(isize, @intCast(cnt)));
}

/// insert n lines at the cursor, pushing down the lines below it in the scrolling region
pub fn insertLine(self: *Screen, n: usize) !void {
    if (n == 0) return;

    self.cursor.pending_wrap = false;
    // Don't insert if outside scroll region
    if (!self.withinScrollingRegion()) return;

    const adjusted_n = @min(self.scrolling_region.bottom - self.cursor.row + 1, n);
    const stride = (self.width) * adjusted_n;

    var row: usize = self.scrolling_region.bottom;
    while (row >= self.cursor.row + adjusted_n) : (row -|= 1) {
        var col: usize = self.scrolling_region.left;
        while (col <= self.scrolling_region.right) : (col += 1) {
            const i = self.rowIndex(row, col);
            try self.buf[i].copyFrom(self.allocator, self.buf[i - stride]);
        }
    }

    row = self.cursor.row;
    while (row < self.cursor.row + adjusted_n) : (row += 1) {
        var col: usize = self.scrolling_region.left;
        while (col <= self.scrolling_region.right) : (col += 1) {
            const i = self.rowIndex(row, col);
            self.buf[i].erase(self.allocator, self.cursor.style.bg);
        }
    }
    const sr_top: u32 = @intCast(self.visible_top + self.cursor.row);
    const sr_bottom: u32 = @intCast(self.visible_top + self.scrolling_region.bottom);
    self.shiftMarksDown(sr_top, sr_bottom, @intCast(adjusted_n));
    self.linesMoved(@intCast(adjusted_n));
}

pub fn eraseBelow(self: *Screen) void {
    self.eraseRight();
    // erase all cells from the row below cursor to the bottom of the visible area
    const start = self.rowIndex(self.cursor.row + 1, 0);
    const end = self.rowIndex(self.height, 0);
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
    self.collapseMarks(self.visible_top + self.cursor.row, self.cursor.col, self.visible_top + self.height -| 1, std.math.maxInt(u16));
}

pub fn eraseAbove(self: *Screen) void {
    self.eraseLeft();
    // erase from the top of the visible area up to (but not including) cursor row
    const start = self.rowIndex(0, 0);
    const end = self.rowIndex(self.cursor.row, 0);
    for (start..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
    self.collapseMarks(self.visible_top, 0, self.visible_top + self.cursor.row, self.cursor.col);
}

pub fn eraseAll(self: *Screen) void {
    const end = self.rowIndex(self.height, 0);
    for (self.rowIndex(0, 0)..end) |i| {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
    self.collapseMarks(self.visible_top, 0, self.visible_top + self.height -| 1, std.math.maxInt(u16));
}

/// Clear scrollback while leaving the visible viewport intact.
pub fn clearHistory(self: *Screen, allocator: std.mem.Allocator) void {
    const history = self.visible_top;
    if (self.cold) |cold| {
        cold.drop_all();
        cold.dropped_rows += history - self.cold_overlap;
    } else self.dropped += history;

    self.freeRows(allocator, 0, history);
    self.ring.advance(history);
    self.buf = self.ring.window();
    self.shiftMarksUp(0, std.math.maxInt(u32), @intCast(history));
    self.visible_top = 0;
    self.cold_overlap = 0;
}

pub fn deleteCharacters(self: *Screen, n: usize) !void {
    if (n == 0) return;
    if (!self.withinScrollingRegion()) return;

    self.cursor.pending_wrap = false;
    var col = self.cursor.col;
    while (col <= self.scrolling_region.right) : (col += 1) {
        const i = self.rowIndex(self.cursor.row, col);
        if (col + n <= self.scrolling_region.right)
            try self.buf[i].copyFrom(self.allocator, self.buf[self.rowIndex(self.cursor.row, col + n)])
        else
            self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn insertCharacters(self: *Screen, n: usize) !void {
    if (n == 0) return;
    if (!self.withinScrollingRegion()) return;
    self.cursor.pending_wrap = false;
    var col = self.scrolling_region.right;
    while (true) : (col -= 1) {
        const i = self.rowIndex(self.cursor.row, col);
        if (col >= self.cursor.col + n)
            try self.buf[i].copyFrom(self.allocator, self.buf[self.rowIndex(self.cursor.row, col - n)])
        else
            self.buf[i].erase(self.allocator, self.cursor.style.bg);
        if (col == self.cursor.col) break;
    }
}

pub fn reverseIndex(self: *Screen) !void {
    if (self.cursor.row != self.scrolling_region.top or
        self.cursor.col < self.scrolling_region.left or
        self.cursor.col > self.scrolling_region.right)
        self.cursorUp(1)
    else
        try self.scrollDown(1);
}

/// scroll the scrolling region up by n lines, without adding them to the history
pub fn scrollUp(self: *Screen, n: usize) !void {
    const cur_row = self.cursor.row;
    const cur_col = self.cursor.col;
    const wrap = self.cursor.pending_wrap;
    defer {
        self.cursor.row = cur_row;
        self.cursor.col = cur_col;
        self.cursor.pending_wrap = wrap;
    }
    self.cursor.col = self.scrolling_region.left;
    self.cursor.row = self.scrolling_region.top;
    try self.deleteLine(n);
}

pub fn scrollDown(self: *Screen, n: usize) !void {
    const cur_row = self.cursor.row;
    const cur_col = self.cursor.col;
    const wrap = self.cursor.pending_wrap;
    defer {
        self.cursor.row = cur_row;
        self.cursor.col = cur_col;
        self.cursor.pending_wrap = wrap;
    }
    self.cursor.col = self.scrolling_region.left;
    self.cursor.row = self.scrolling_region.top;
    try self.insertLine(n);
}

test "scrollback ring drops the oldest line once full and keeps recent history" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 2);
    defer screen.deinit(alloc);

    var i: u8 = 0;
    while (i < 8) : (i += 1) {
        screen.cursor.col = 0;
        try screen.print(&.{'0' + i}, 1, false, false);
        try screen.index();
    }

    try testing.expectEqualStrings("5", screen.buf[0].char.bytes());
    try testing.expectEqualStrings("6", screen.buf[4].char.bytes());
    try testing.expectEqualStrings("7", screen.buf[8].char.bytes());
    try testing.expectEqualStrings(" ", screen.buf[12].char.bytes());
    try testing.expectEqual(@as(usize, 2), screen.historySize());
}

test "clearHistory drops scrollback but keeps viewport content and marks" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 2);
    defer screen.deinit(alloc);
    try screen.createCold(alloc, 64 * 1024);

    var i: u8 = 0;
    while (i < 10) : (i += 1) {
        screen.cursor.col = 0;
        try screen.print(&.{'0' + i}, 1, false, false);
        try screen.index();
    }
    try testing.expect(screen.hotHistorySize() > 0);
    try testing.expect(screen.coldRows() > 0);
    try expectRow(&screen, 0, "9  ");

    screen.cursor.row = 0;
    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    screen.cursor.row = 1;
    try screen.index();
    try testing.expectEqual(@as(u32, 1), screen.prompt_marks.items[0].row);

    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try testing.expectEqual(@as(usize, 2), screen.prompt_marks.items.len);
    try testing.expectEqual(@as(u32, 3), screen.prompt_marks.items[1].row);
    screen.cursor.col = 0;
    try screen.print("P", 1, false, false);
    const row_number = screen.selectionRow(1);

    screen.clearHistory(alloc);

    try testing.expectEqual(@as(usize, 0), screen.historySize());
    try testing.expectEqual(@as(usize, 0), screen.visible_top);
    try testing.expectEqual(@as(usize, 0), screen.coldRows());
    try expectRow(&screen, 0, "   ");
    try expectRow(&screen, 1, "P  ");
    try testing.expectEqual(row_number, screen.selectionRow(1));
    try testing.expectEqual(@as(usize, 1), screen.prompt_marks.items.len);
    try testing.expectEqual(@as(u32, 1), screen.prompt_marks.items[0].row);

    try screen.index();
    try screen.index();
    try testing.expectEqual(@as(usize, 2), screen.historySize());
    try testing.expectEqual(row_number, screen.selectionRow(1) - 2);
}

test "clearHistory without a cold store keeps row numbers" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 2);
    defer screen.deinit(alloc);

    for (0..6) |_| try screen.index();
    try screen.print("P", 1, false, false);
    const row_number = screen.selectionRow(1);

    screen.clearHistory(alloc);

    try testing.expectEqual(@as(usize, 0), screen.historySize());
    try expectRow(&screen, 1, "P  ");
    try testing.expectEqual(row_number, screen.selectionRow(1));
}

test "print: a wrap on the bottom row scrolls instead of overwriting it" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 5, 2, 10);
    defer screen.deinit(alloc);

    screen.cursor.row = 1;
    screen.cursor.col = 0;
    for ("ABCDEF") |ch| try screen.print(&.{ch}, 1, true, false);

    try testing.expectEqualStrings("A", screen.buf[screen.rowIndex(0, 0)].char.bytes());
    try testing.expectEqualStrings("E", screen.buf[screen.rowIndex(0, 4)].char.bytes());
    try testing.expectEqualStrings("F", screen.buf[screen.rowIndex(1, 0)].char.bytes());
}

fn expectRow(screen: *Screen, row: u16, expected: []const u8) !void {
    for (expected, 0..) |ch, col|
        try std.testing.expectEqualStrings(&.{ch}, screen.buf[screen.rowIndex(row, col)].char.bytes());
}

test "insertCharacters shifts cells right and drops cells past the right margin" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.init(alloc, 6, 2);
    defer screen.deinit(alloc);

    for ("abcdef") |ch| try screen.print(&.{ch}, 1, false, false);

    // ICH 2 at column 2: "abcdef" -> "ab  cd" (ef pushed off)
    screen.cursor.col = 2;
    try screen.insertCharacters(2);
    try expectRow(&screen, 0, "ab  cd");

    // n larger than the remaining row blanks to the right margin
    try screen.insertCharacters(100);
    try expectRow(&screen, 0, "ab    ");
}

test "print in insert mode makes room instead of overwriting" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.init(alloc, 10, 2);
    defer screen.deinit(alloc);

    for ("abcdefgh") |ch| try screen.print(&.{ch}, 1, false, false);

    // Move back 4 columns and insert "XY" as readline does with ich
    screen.cursor.col = 4;
    for ("XY") |ch| try screen.print(&.{ch}, 1, false, true);

    try expectRow(&screen, 0, "abcdXYefgh");
    try testing.expectEqual(@as(u16, 6), screen.cursor.col);
}

fn printAll(screen: *Screen, text: []const u8) !void {
    for (text) |c| try screen.print(&[_]u8{c}, 1, true, false);
}

test "encodeRows writes styles, hyperlinks, prompt marks and joins soft wraps" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 5, 3);
    defer screen.deinit(alloc);
    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "$ ");
    screen.cursor.style.bold = true;
    screen.cursor.style.fg = .{ .index = 1 };
    try printAll(&screen, "abcdef"); // soft wraps after "abc"
    screen.cursor.style = .{};
    try screen.cursor.uri.appendSlice(alloc, "file:///x");
    try printAll(&screen, "g");
    screen.cursor.uri.clearRetainingCapacity();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try screen.encodeRows(&out.writer, 0, screen.contentRows());
    try std.testing.expectEqualStrings(
        "\x1b]133;A\x1b\\$ \x1b[0;1;31mabcdef\x1b[0m\x1b]8;;file:///x\x1b\\g\x1b]8;;\x1b\\",
        out.written(),
    );
}

test "currentPrompt follows the last prompt start mark" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    try testing.expect(screen.currentPrompt() == null);

    screen.cursor.row = 2;
    try screen.addPromptMark(alloc, .prompt_start, null, .events);
    var prompt = screen.currentPrompt().?;
    try testing.expectEqual(@as(u32, 2), prompt.start.row);
    try testing.expectEqual(PromptClick.events, prompt.start.click);
    try testing.expect(prompt.input == null);

    screen.cursor.col = 2;
    try screen.addPromptMark(alloc, .input_start, null, .none);
    prompt = screen.currentPrompt().?;
    try testing.expectEqual(@as(u16, 2), prompt.input.?.col);

    screen.cursor.row = 3;
    screen.cursor.col = 0;
    try screen.addPromptMark(alloc, .output_start, null, .none);
    try testing.expect(screen.currentPrompt() == null);
    try screen.addPromptMark(alloc, .output_end, 0, .none);
    try testing.expect(screen.currentPrompt() == null);

    screen.cursor.row = 4;
    try screen.addPromptMark(alloc, .prompt_start, null, .keys);
    try testing.expectEqual(PromptClick.keys, screen.currentPrompt().?.start.click);
}

test "promptClickMove counts characters on the cursor line and clamps to the input" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.init(alloc, 20, 3);
    defer screen.deinit(alloc);
    try screen.addPromptMark(alloc, .prompt_start, null, .keys);
    try printAll(&screen, "$ ");
    try screen.addPromptMark(alloc, .input_start, null, .none);
    try printAll(&screen, "echo hi");
    const input = screen.currentPrompt().?.input;

    try testing.expectEqual(@as(?i32, -2), screen.promptClickMove(input, 0, 7));
    try testing.expectEqual(@as(?i32, -7), screen.promptClickMove(input, 0, 2));
    try testing.expectEqual(@as(?i32, -7), screen.promptClickMove(input, 0, 0));
    try testing.expectEqual(@as(?i32, 0), screen.promptClickMove(input, 0, 15));
    try testing.expectEqual(@as(?i32, null), screen.promptClickMove(input, 1, 0));

    screen.cursor.col = 4;
    try testing.expectEqual(@as(?i32, 5), screen.promptClickMove(input, 0, 15));
    try testing.expectEqual(@as(?i32, -4), screen.promptClickMove(null, 0, 0));
}

test "promptClickMove counts a wide character once and follows soft wraps" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.init(alloc, 6, 3);
    defer screen.deinit(alloc);
    try screen.addPromptMark(alloc, .prompt_start, null, .keys);
    try printAll(&screen, "$ ");
    try screen.addPromptMark(alloc, .input_start, null, .none);
    try printAll(&screen, "a");
    try screen.print("\u{4e16}", 2, true, false);
    try printAll(&screen, "bcd"); // soft wraps after "b"
    const input = screen.currentPrompt().?.input;

    try testing.expectEqual(@as(?i32, -4), screen.promptClickMove(input, 0, 3));
    try testing.expectEqual(@as(?i32, -4), screen.promptClickMove(input, 0, 4));
    try testing.expectEqual(@as(?i32, -3), screen.promptClickMove(input, 0, 5));
    try testing.expectEqual(@as(?i32, -2), screen.promptClickMove(input, 1, 0));
    try testing.expectEqual(@as(?i32, 0), screen.promptClickMove(input, 1, 4));
}

test "encodeLine writes one logical line without prompt marks" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 5, 4);
    defer screen.deinit(alloc);
    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "$ ");
    screen.cursor.style.bold = true;
    try printAll(&screen, "abcdef"); // soft wraps after "abc"
    screen.cursor.style = .{};
    screen.cursor.col = 0;
    try screen.index();
    try screen.cursor.uri.appendSlice(alloc, "file:///x");
    try printAll(&screen, "gh");
    screen.cursor.uri.clearRetainingCapacity();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const first = try screen.encodeLine(&out.writer, 0, screen.contentRows());
    try std.testing.expectEqual(EncodedLine{ .rows = 2, .display_width = 8 }, first);
    try std.testing.expectEqualStrings("$ \x1b[0;1mabcdef\x1b[0m", out.written());

    out.clearRetainingCapacity();
    const second = try screen.encodeLine(&out.writer, 2, screen.contentRows());
    try std.testing.expectEqual(EncodedLine{ .rows = 1, .display_width = 2 }, second);
    try std.testing.expectEqualStrings("\x1b]8;;file:///x\x1b\\gh\x1b]8;;\x1b\\", out.written());
}

test "encodeRows output parses back into the same cells" {
    const Parser = @import("Parser.zig");
    const alloc = std.testing.allocator;
    var src = try Screen.init(alloc, 8, 3);
    defer src.deinit(alloc);
    try printAll(&src, "ab");
    src.cursor.style = .{ .italic = true, .ul_style = .curly, .ul = .{ .rgb = .{ 1, 2, 3 } }, .bg = .{ .index = 200 } };
    try printAll(&src, "cd");
    src.cursor.style = .{};
    src.cursor.col = 0;
    try src.index();
    src.cursor.style = .{ .fg = .{ .rgb = .{ 10, 20, 30 } }, .reverse = true, .bg = .{ .index = 12 } };
    try printAll(&src, "xyz");
    src.cursor.style = .{};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try src.encodeRows(&out.writer, 0, src.contentRows());

    var dst = try Screen.init(alloc, 8, 3);
    defer dst.deinit(alloc);
    var parser: Parser = .{ .buf = .init(alloc) };
    defer parser.buf.deinit();
    var reader: std.Io.Reader = .fixed(out.written());
    while (true) {
        const event = parser.parseReader(&reader) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        switch (event) {
            .print => |text| try printAll(&dst, text),
            .c0 => |c| switch (c) {
                .CR => dst.cursor.col = 0,
                .LF => try dst.index(),
                else => {},
            },
            .csi => |seq| if (seq.final == 'm') dst.sgr(seq),
            else => {},
        }
    }
    for (0..2) |row| for (0..8) |col| {
        const a = &src.buf[row * 8 + col];
        const b = &dst.buf[row * 8 + col];
        try std.testing.expectEqualStrings(a.char.bytes(), b.char.bytes());
        try std.testing.expect(std.meta.eql(a.style, b.style));
    };
}

test "lazy scrollback only initialises used rows and frees them on deinit" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 100);
    defer screen.deinit(alloc);

    const wide: [Grapheme.inline_capacity + 4]u8 = @splat('x');
    screen.buf[screen.rowIndex(0, 0)].char.set(alloc, &wide);

    screen.cursor.row = 1;
    var i: usize = 0;
    while (i < 5) : (i += 1) try screen.index();

    try testing.expectEqual(@as(usize, 5), screen.historySize());
    try testing.expectEqualStrings(&wide, screen.buf[0].char.bytes());
    try testing.expectEqualStrings(" ", screen.buf[screen.rowIndex(1, 0)].char.bytes());
}

test "geometric resize to a wider width blanks the untouched tail" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var src = try Screen.initScrollback(alloc, 4, 2, 10);
    defer src.deinit(alloc);

    for ("ABCD") |ch| try src.print(&.{ch}, 1, false, false);
    src.cursor.row = 1;
    src.cursor.col = 0;
    try src.index(); // push "ABCD" into history
    src.cursor.row = 0;
    src.cursor.col = 0;
    for ("EFGH") |ch| try src.print(&.{ch}, 1, false, false);

    var dst = try Screen.initScrollback(alloc, 8, 2, 10);
    defer dst.deinit(alloc);
    try src.copyHistoryTo(alloc, &dst);
    try src.copyViewportTo(alloc, &dst);

    try testing.expectEqualStrings("D", dst.buf[3].char.bytes());
    try testing.expectEqualStrings(" ", dst.buf[4].char.bytes());
    try testing.expectEqual(@as(u8, 1), dst.buf[4].width);
    try testing.expectEqual(@as(u8, 1), dst.buf[7].width);

    const vp_tail = &dst.buf[dst.rowIndex(0, 5)];
    try testing.expectEqualStrings(" ", vp_tail.char.bytes());
    try testing.expectEqual(@as(u8, 1), vp_tail.width);
}

fn printLines(screen: *Screen, lines: []const u8) !void {
    for (lines, 0..) |ch, i| {
        screen.cursor.col = 0;
        try screen.print(&.{ch}, 1, false, false);
        if (i + 1 < lines.len) try screen.index();
    }
}

test "resizeVertical grow pulls history up without reallocating" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 100);
    defer screen.deinit(alloc);

    // history: 0 1 2 3 ; viewport: 4 (row0), 5 (row1, cursor)
    try printLines(&screen, "012345");
    try testing.expectEqual(@as(usize, 4), screen.historySize());
    const buf_ptr = screen.buf.ptr;

    screen.resizeVertical(alloc, 4);

    try testing.expectEqual(buf_ptr, screen.buf.ptr); // no reallocation
    try testing.expectEqual(@as(u16, 4), screen.height);
    try testing.expectEqual(@as(usize, 2), screen.visible_top); // pulled 2 up
    try testing.expectEqual(@as(u16, 3), screen.cursor.row);
    try expectRow(&screen, 0, "2");
    try expectRow(&screen, 1, "3");
    try expectRow(&screen, 2, "4");
    try expectRow(&screen, 3, "5");
}

test "resizeVertical shrink pushes rows into history" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 4, 100);
    defer screen.deinit(alloc);

    // history: 0 1 ; viewport: 2 3 4 5 (cursor on 5, row3)
    try printLines(&screen, "012345");
    try testing.expectEqual(@as(usize, 2), screen.historySize());
    const buf_ptr = screen.buf.ptr;

    screen.resizeVertical(alloc, 2);

    try testing.expectEqual(buf_ptr, screen.buf.ptr);
    try testing.expectEqual(@as(u16, 2), screen.height);
    try testing.expectEqual(@as(usize, 4), screen.visible_top);
    try testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try expectRow(&screen, 0, "4");
    try expectRow(&screen, 1, "5");
    try testing.expectEqualStrings("2", screen.buf[8].char.bytes());
    try testing.expectEqualStrings("3", screen.buf[12].char.bytes());
}

test "resizeVertical grow blanks newly-exposed rows including stale content" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 100);
    defer screen.deinit(alloc);

    screen.cursor.row = 0;
    screen.cursor.col = 0;
    try screen.print(&.{'X'}, 1, false, false);
    screen.buf[8].char.set(alloc, "Z");
    screen.buf[9].char.set(alloc, "Z");

    screen.resizeVertical(alloc, 4);

    try testing.expectEqual(@as(u16, 4), screen.height);
    try testing.expectEqual(@as(usize, 0), screen.visible_top);
    try testing.expectEqualStrings("X", screen.buf[0].char.bytes());
    try testing.expectEqualStrings(" ", screen.buf[8].char.bytes());
    try testing.expectEqual(@as(u8, 1), screen.buf[8].width);
    try testing.expectEqualStrings(" ", screen.buf[9].char.bytes());
}

test "extractRangeText joins soft-wrapped rows and trims hard lines" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 3, 10);
    defer screen.deinit(alloc);

    try printAll(&screen, "abcdef");
    screen.cursor.col = 0;
    try screen.index();
    try printAll(&screen, "xy");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try screen.extractRangeText(alloc, 0, screen.contentRows(), &out);
    try testing.expectEqualStrings("abcdef\nxy", out.items);
}

test "a prompt start ends a line that the shell padded until it wrapped" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 3, 10);
    defer screen.deinit(alloc);

    try printAll(&screen, "ab   ");
    screen.cursor.col = 0;
    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "$ x");

    try testing.expect(!screen.rowWrapped(0));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try screen.extractRangeText(alloc, 0, screen.contentRows(), &out);
    try testing.expectEqualStrings("ab\n$ x", out.items);
}

test "full scrollback evicts logical lines into the cold store" {
    const alloc = std.testing.allocator;
    var screen = try Screen.initScrollback(alloc, 4, 2, 3);
    defer screen.deinit(alloc);
    try screen.createCold(alloc, 4096);
    const cold = screen.cold.?;

    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "abcdefghij"); // 3 rows
    for ([_][]const u8{ "1", "2", "3", "4" }) |text| {
        screen.cursor.col = 0;
        try screen.index();
        try printAll(&screen, text);
    }
    // 7 rows printed, 5 rows fit: the first line (3 rows) is evicted when its first row drops
    try std.testing.expectEqual(1, cold.lines);
    const line = (try cold.get(0)).?;
    try std.testing.expectEqualStrings("abcdefghij", line.text);
    try std.testing.expectEqual(10, line.display_width);
    try std.testing.expect(line.has_marks());
    try std.testing.expectEqual(1, screen.cold_overlap);
    try std.testing.expectEqual(3, screen.coldRows());
    try std.testing.expectEqual(2, screen.hotHistorySize());
    try std.testing.expectEqual(5, screen.historySize());

    for ([_][]const u8{ "5", "6" }) |text| {
        screen.cursor.col = 0;
        try screen.index();
        try printAll(&screen, text);
    }
    try std.testing.expectEqual(2, cold.lines);
    try std.testing.expectEqualStrings("1", (try cold.get(1)).?.text);
    try std.testing.expectEqual(0, screen.cold_overlap);
    try std.testing.expectEqual(7, screen.historySize());
}

test "encodeRowsUntil keeps blank cells before the end position" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 3);
    defer screen.deinit(alloc);
    try printAll(&screen, "first");
    screen.cursor.col = 0;
    try screen.index();
    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "$ ");
    try screen.addPromptMark(alloc, .input_start, null, .none);
    try printAll(&screen, "  xy");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try screen.encodeRowsUntil(&out.writer, 0, .{ .row = 1, .col = 2 });
    try std.testing.expectEqualStrings("first\r\n\x1b]133;A\x1b\\$ ", out.written());

    out.clearRetainingCapacity();
    try screen.encodeRowFrom(&out.writer, .{ .row = 1, .col = 2 });
    try std.testing.expectEqualStrings("\x1b]133;B\x1b\\  xy", out.written());

    out.clearRetainingCapacity();
    try screen.encodeRowsUntil(&out.writer, 1, .{ .row = 1, .col = 9 });
    try std.testing.expectEqualStrings("\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\  xy   ", out.written());

    out.clearRetainingCapacity();
    try screen.encodeRowFrom(&out.writer, .{ .row = 1, .col = 9 });
    try std.testing.expectEqualStrings("", out.written());
}

test "deinit after a ring wrap frees hyperlinks in recycled rows" {
    const alloc = std.testing.allocator;
    var screen = try Screen.initScrollback(alloc, 7, 3, 2);
    defer screen.deinit(alloc);
    try screen.cursor.uri.appendSlice(alloc, "file:///x");
    for (0..40) |_| {
        try printAll(&screen, "abcdefg");
        screen.cursor.col = 0;
        try screen.index();
    }
    screen.cursor.uri.clearRetainingCapacity();
}

test "deinit after a vertical shrink frees hyperlinks below the viewport" {
    const alloc = std.testing.allocator;
    var screen = try Screen.initScrollback(alloc, 5, 6, 10);
    defer screen.deinit(alloc);
    try screen.cursor.uri.appendSlice(alloc, "file:///x");
    for (0..5) |_| {
        try printAll(&screen, "ab");
        screen.cursor.col = 0;
        try screen.index();
    }
    screen.cursor.uri.clearRetainingCapacity();
    screen.cursor.row = 0;
    screen.resizeVertical(alloc, 2);
}

fn testRows(screen: *const Screen, buf: []u8) []const u8 {
    for (0..screen.height) |r| {
        const bytes = screen.buf[screen.rowIndex(r, 0)].char.bytes();
        buf[r] = if (bytes.len == 0) ' ' else bytes[0];
    }
    return buf[0..screen.height];
}

fn testScreen(alloc: std.mem.Allocator) !Screen {
    var screen = try Screen.init(alloc, 4, 5);
    for ("12345", 0..) |ch, r| {
        screen.cursor.row = @intCast(r);
        screen.cursor.col = 0;
        try screen.print(&.{ch}, 1, false, false);
    }
    return screen;
}

test "deleteLine removes lines at the cursor row" {
    const alloc = std.testing.allocator;
    var screen = try testScreen(alloc);
    defer screen.deinit(alloc);
    var buf: [5]u8 = undefined;
    screen.cursor.row = 2;
    try screen.deleteLine(1);
    try std.testing.expectEqualStrings("1245 ", testRows(&screen, &buf));
    screen.cursor.row = 1;
    try screen.deleteLine(9);
    try std.testing.expectEqualStrings("1    ", testRows(&screen, &buf));
}

test "insertLine inserts lines at the cursor row" {
    const alloc = std.testing.allocator;
    var screen = try testScreen(alloc);
    defer screen.deinit(alloc);
    var buf: [5]u8 = undefined;
    screen.cursor.row = 2;
    try screen.insertLine(1);
    try std.testing.expectEqualStrings("12 34", testRows(&screen, &buf));
    screen.cursor.row = 4;
    try screen.insertLine(1);
    try std.testing.expectEqualStrings("12 3 ", testRows(&screen, &buf));
}

test "index at the bottom of a scrolling region scrolls only the region" {
    const alloc = std.testing.allocator;
    var screen = try testScreen(alloc);
    defer screen.deinit(alloc);
    var buf: [5]u8 = undefined;
    screen.scrolling_region.top = 1;
    screen.scrolling_region.bottom = 3;
    screen.cursor.row = 3;
    try screen.index();
    try std.testing.expectEqualStrings("134 5", testRows(&screen, &buf));
    try std.testing.expectEqual(3, screen.cursor.row);
}

fn expectMarksSorted(screen: *const Screen) !void {
    const marks = screen.prompt_marks.items;
    for (1..marks.len) |i|
        try std.testing.expect(markKey(marks[i - 1].row, marks[i - 1].col) <= markKey(marks[i].row, marks[i].col));
}

fn testMark(screen: *Screen, row: u16, col: u16, kind: PromptMarkKind, exit_code: ?i32) !void {
    screen.cursor.row = row;
    screen.cursor.col = col;
    try screen.addPromptMark(screen.allocator, kind, exit_code, .none);
}

fn expectMark(mark: PromptMark, kind: PromptMarkKind, row: u32, col: u16) !void {
    try std.testing.expectEqual(kind, mark.kind);
    try std.testing.expectEqual(row, mark.row);
    try std.testing.expectEqual(col, mark.col);
}

test "eraseAll collapses the marks so the next prompt's marks stay in order" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    try testMark(&screen, 1, 0, .prompt_start, null);
    try testMark(&screen, 1, 2, .input_start, null);
    try testMark(&screen, 2, 0, .output_start, null);
    try testMark(&screen, 3, 0, .output_end, 0);

    screen.cursor.row = 0;
    screen.cursor.col = 0;
    screen.eraseAll();
    try std.testing.expectEqual(1, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .output_end, 0, 0);

    try screen.addPromptMark(alloc, .prompt_start, null, .none);
    try printAll(&screen, "$ ");
    try screen.addPromptMark(alloc, .input_start, null, .none);
    try expectMarksSorted(&screen);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try screen.encodeRows(&out.writer, 0, 1);
    try std.testing.expectEqualStrings("\x1b]133;D;0\x1b\\\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\", out.written());
}

test "eraseBelow keeps the marks at the cursor and moves the later ones to it" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    try testMark(&screen, 1, 0, .prompt_start, null);
    try testMark(&screen, 1, 2, .input_start, null);
    screen.eraseBelow();
    try std.testing.expectEqual(2, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .prompt_start, 1, 0);
    try expectMark(screen.prompt_marks.items[1], .input_start, 1, 2);

    try testMark(&screen, 2, 0, .output_start, null);
    try testMark(&screen, 3, 0, .output_end, 1);
    screen.cursor.row = 1;
    screen.cursor.col = 5;
    screen.eraseBelow();
    try std.testing.expectEqual(3, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .prompt_start, 1, 0);
    try expectMark(screen.prompt_marks.items[1], .input_start, 1, 2);
    try expectMark(screen.prompt_marks.items[2], .output_end, 1, 5);
    try std.testing.expectEqual(@as(?i32, 1), screen.prompt_marks.items[2].exit_code);
}

test "eraseAbove moves the marks up to the cursor to the screen start" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    try testMark(&screen, 1, 0, .output_start, null);
    try testMark(&screen, 1, 3, .output_end, 2);
    try testMark(&screen, 2, 0, .prompt_start, null);
    try testMark(&screen, 2, 2, .input_start, null);
    screen.cursor.row = 2;
    screen.cursor.col = 1;
    screen.eraseAbove();
    try expectMarksSorted(&screen);
    try std.testing.expectEqual(3, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .output_end, 0, 0);
    try expectMark(screen.prompt_marks.items[1], .prompt_start, 0, 0);
    try expectMark(screen.prompt_marks.items[2], .input_start, 2, 2);
    const prompt = screen.currentPrompt().?;
    try std.testing.expectEqual(@as(u16, 2), prompt.input.?.col);
    try std.testing.expectEqual(ShellState{ .at_prompt_with_input = .{ .last_exit_code = 2 } }, screen.shellState());
}

test "repeated clears keep a bounded number of marks" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    for (0..10) |_| {
        screen.cursor.row = 0;
        screen.cursor.col = 0;
        screen.eraseAll();
        try std.testing.expect(screen.prompt_marks.items.len <= 3);
        try testMark(&screen, 0, 0, .prompt_start, null);
        try testMark(&screen, 0, 2, .input_start, null);
        try testMark(&screen, 1, 0, .output_start, null);
        try testMark(&screen, 2, 0, .output_end, 0);
        try expectMarksSorted(&screen);
    }
    for (0..10) |_| {
        screen.eraseAll();
        try std.testing.expect(screen.prompt_marks.items.len <= 3);
        try testMark(&screen, 0, 0, .prompt_start, null);
        try testMark(&screen, 0, 2, .input_start, null);
        try expectMarksSorted(&screen);
    }
}

test "collapsing marks keeps the shell state" {
    const alloc = std.testing.allocator;
    const seqs = [_][]const u8{ "ABCD", "ABCDA", "ABCDAB", "ABC", "ABAB", "BA", "DADB", "CDCB", "AB", "DCDA" };
    for (seqs) |seq| {
        var screen = try Screen.init(alloc, 10, 12);
        defer screen.deinit(alloc);
        for (seq, 1..) |c, row| {
            const kind: PromptMarkKind = switch (c) {
                'A' => .prompt_start,
                'B' => .input_start,
                'C' => .output_start,
                else => .output_end,
            };
            try testMark(&screen, @intCast(row), 0, kind, if (c == 'D') @intCast(row) else null);
        }
        const state = screen.shellState();
        const exit_code = screen.lastExitCode();
        const prompt = screen.currentPrompt();
        screen.eraseAll();
        try std.testing.expect(screen.prompt_marks.items.len <= 3);
        try std.testing.expectEqual(state, screen.shellState());
        try std.testing.expectEqual(exit_code, screen.lastExitCode());
        const after = screen.currentPrompt();
        try std.testing.expectEqual(prompt == null, after == null);
        if (prompt) |p| try std.testing.expectEqual(p.input == null, after.?.input == null);
    }
}

test "erases do not move marks in the history" {
    const alloc = std.testing.allocator;
    var screen = try Screen.initScrollback(alloc, 5, 2, 10);
    defer screen.deinit(alloc);
    try testMark(&screen, 0, 0, .prompt_start, null);
    screen.cursor.row = 1;
    try screen.index();
    try screen.index();
    try std.testing.expectEqual(2, screen.visible_top);
    try testMark(&screen, 1, 0, .output_start, null);
    screen.eraseAll();
    try std.testing.expectEqual(2, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .prompt_start, 0, 0);
    try expectMark(screen.prompt_marks.items[1], .output_start, 2, 0);
}

test "insertLine moves the marks below the cursor down" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    try testMark(&screen, 0, 0, .prompt_start, null);
    try testMark(&screen, 2, 0, .output_start, null);
    try testMark(&screen, 3, 4, .output_end, 0);
    screen.cursor.row = 1;
    screen.cursor.col = 0;
    try screen.insertLine(1);
    try expectMarksSorted(&screen);
    try std.testing.expectEqual(3, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .prompt_start, 0, 0);
    try expectMark(screen.prompt_marks.items[1], .output_start, 3, 0);
    try expectMark(screen.prompt_marks.items[2], .output_end, 4, 4);
}

test "insertLine removes the marks pushed out of the scrolling region" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    screen.scrolling_region.top = 1;
    screen.scrolling_region.bottom = 3;
    try testMark(&screen, 1, 0, .prompt_start, null);
    try testMark(&screen, 2, 0, .output_start, null);
    try testMark(&screen, 3, 0, .output_end, 0);
    try testMark(&screen, 4, 0, .prompt_start, null);
    screen.cursor.row = 1;
    try screen.insertLine(2);
    try expectMarksSorted(&screen);
    try std.testing.expectEqual(2, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .prompt_start, 3, 0);
    try expectMark(screen.prompt_marks.items[1], .prompt_start, 4, 0);
}

test "reverseIndex at the region top moves the marks down" {
    const alloc = std.testing.allocator;
    var screen = try Screen.init(alloc, 10, 5);
    defer screen.deinit(alloc);
    screen.scrolling_region.top = 1;
    screen.scrolling_region.bottom = 3;
    try testMark(&screen, 0, 0, .output_end, 0);
    try testMark(&screen, 1, 0, .prompt_start, null);
    try testMark(&screen, 3, 0, .output_start, null);
    screen.cursor.row = 1;
    screen.cursor.col = 5;
    try screen.reverseIndex();
    try expectMarksSorted(&screen);
    try std.testing.expectEqual(2, screen.prompt_marks.items.len);
    try expectMark(screen.prompt_marks.items[0], .output_end, 0, 0);
    try expectMark(screen.prompt_marks.items[1], .prompt_start, 2, 0);
    try std.testing.expectEqual(@as(u16, 5), screen.cursor.col);
}
