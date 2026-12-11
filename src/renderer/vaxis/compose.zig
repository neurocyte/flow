const std = @import("std");
const vaxis = @import("vaxis");
const RGB = @import("color").RGB;
const Layer = @import("Layer.zig");

pub const Frame = struct {
    allocator: std.mem.Allocator,
    root: *vaxis.Screen,
    targets: []Layer.Target,
    multi_cursor: bool,
    cursor_color: RGB,
    secondary_color: RGB,

    const Self = @This();

    pub fn draw(self: *Self, order: []const u32) void {
        for (order) |idx| draw_target(&self.targets[idx]);
    }

    pub fn reset_cursors(self: *Self) void {
        for (self.targets) |*t| reset_screen_cursors(self.allocator, &t.src.screen);
        reset_screen_cursors(self.allocator, self.root);
    }

    fn cell_px(self: *const Self) struct { i32, i32 } {
        const size = Layer.cell_size_px(self.root) orelse return .{ 1, 1 };
        return .{ @max(1, size.w), @max(1, size.h) };
    }

    pub fn downgrade_cursor_shape(self: *Self) void {
        if (self.multi_cursor) return;
        for (self.targets) |*t| {
            const src = &t.src.screen;
            if (src.cursor_secondary.len == 0) continue;
            src.cursor_shape = switch (src.cursor_shape) {
                .beam => .block,
                .beam_blink => .block_blink,
                .underline => .block,
                .underline_blink => .block_blink,
                else => src.cursor_shape,
            };
        }
    }

    fn cursor_root_pos(self: *Self, src_row: u16, src_col: u16, layer: *const Layer, occluders: []const u32) ?struct { row: u16, col: u16 } {
        const cw, const ch = self.cell_px();
        const r = @divFloor(layer.origin_px_y, ch) + @as(i32, @intCast(src_row));
        const c = @divFloor(layer.origin_px_x, cw) + @as(i32, @intCast(src_col));
        const scr = self.root;
        if (r < 0 or c < 0 or r >= scr.height or c >= scr.width) return null;
        const row: u16 = @intCast(r);
        const col: u16 = @intCast(c);
        if (self.cursor_occluded(row, col, occluders)) return null;
        return .{ .row = row, .col = col };
    }

    fn cursor_occluded(self: *Self, r: u16, c: u16, occluders: []const u32) bool {
        const cw, const ch = self.cell_px();
        for (occluders) |idx| {
            const o = self.targets[idx].src;
            const orow = @divFloor(o.origin_px_y, ch);
            const ocol = @divFloor(o.origin_px_x, cw);
            const oh: i32 = @intCast(o.screen.height);
            const ow: i32 = @intCast(o.screen.width);
            if (@as(i32, r) >= orow and @as(i32, r) < orow + oh and
                @as(i32, c) >= ocol and @as(i32, c) < ocol + ow) return true;
        }
        return false;
    }

    pub fn propagate_focused_cursors_to_root(self: *Self, order: []const u32) bool {
        const scr = self.root;
        var promoted_secondary = false;
        var layer_set_primary = false;

        for (order, 0..) |target_idx, i| {
            const t = &self.targets[target_idx];
            const src = &t.src.screen;
            if (src.cursor_shape == .unfocused) continue;
            const later = order[i + 1 ..];

            const primary_pos = if (src.cursor_vis)
                self.cursor_root_pos(src.cursor.row, src.cursor.col, t.src, later)
            else
                null;

            var promote_idx: ?usize = null;
            if (primary_pos == null and self.multi_cursor) {
                for (src.cursor_secondary, 0..) |sc, si| {
                    if (self.cursor_root_pos(sc.row, sc.col, t.src, later) != null) {
                        promote_idx = si;
                        break;
                    }
                }
            }

            if (primary_pos == null and promote_idx == null) {
                if (!self.multi_cursor) {
                    for (src.cursor_secondary) |sc|
                        if (self.cursor_root_pos(sc.row, sc.col, t.src, later)) |spos|
                            self.paint_solid_cell(spos.row, spos.col, self.secondary_color);
                }
                continue;
            }

            const tp_pos = primary_pos orelse blk: {
                const sc = src.cursor_secondary[promote_idx.?];
                break :blk self.cursor_root_pos(sc.row, sc.col, t.src, later).?;
            };
            scr.cursor_vis = true;
            scr.cursor.row = tp_pos.row;
            scr.cursor.col = tp_pos.col;
            scr.cursor_shape = src.cursor_shape;
            promoted_secondary = primary_pos == null;
            layer_set_primary = true;

            self.allocator.free(scr.cursor_secondary);
            scr.cursor_secondary = &.{};

            if (self.multi_cursor) {
                var count: usize = 0;
                for (src.cursor_secondary, 0..) |sc, si| {
                    if (promote_idx) |p| if (si == p) continue;
                    if (self.cursor_root_pos(sc.row, sc.col, t.src, later) != null) count += 1;
                }
                if (count > 0) {
                    const grown = self.allocator.alloc(@TypeOf(scr.cursor_secondary[0]), count) catch continue;
                    scr.cursor_secondary = grown;
                    var j: usize = 0;
                    for (src.cursor_secondary, 0..) |sc, si| {
                        if (promote_idx) |p| if (si == p) continue;
                        if (self.cursor_root_pos(sc.row, sc.col, t.src, later)) |spos| {
                            scr.cursor_secondary[j] = .{ .row = spos.row, .col = spos.col };
                            j += 1;
                        }
                    }
                }
            } else {
                for (src.cursor_secondary) |sc|
                    if (self.cursor_root_pos(sc.row, sc.col, t.src, later)) |spos|
                        self.paint_solid_cell(spos.row, spos.col, self.secondary_color);
            }
        }

        if (scr.cursor_vis and !layer_set_primary and self.cursor_occluded(scr.cursor.row, scr.cursor.col, order))
            scr.cursor_vis = false;

        return promoted_secondary;
    }

    pub fn paint_unfocused_cell_cursors(self: *Self, order: []const u32) void {
        for (order, 0..) |target_idx, i| {
            const t = &self.targets[target_idx];
            const src = &t.src.screen;
            if (src.cursor_shape != .unfocused) continue;
            const later = order[i + 1 ..];
            if (src.cursor_vis)
                if (self.cursor_root_pos(src.cursor.row, src.cursor.col, t.src, later)) |pos|
                    self.paint_dim_cell(pos.row, pos.col, self.cursor_color);
            for (src.cursor_secondary) |sc|
                if (self.cursor_root_pos(sc.row, sc.col, t.src, later)) |spos|
                    self.paint_dim_cell(spos.row, spos.col, self.secondary_color);
        }
        const scr = self.root;
        if (scr.cursor_shape == .unfocused) {
            if (scr.cursor_vis and !self.cursor_occluded(scr.cursor.row, scr.cursor.col, order))
                self.paint_dim_cell(scr.cursor.row, scr.cursor.col, self.cursor_color);
            for (scr.cursor_secondary) |sc|
                if (!self.cursor_occluded(sc.row, sc.col, order))
                    self.paint_dim_cell(sc.row, sc.col, self.secondary_color);
            scr.cursor_vis = false;
            self.allocator.free(scr.cursor_secondary);
            scr.cursor_secondary = &.{};
        }
    }

    pub fn paint_all_cell_cursors(self: *Self, order: []const u32) void {
        for (order, 0..) |target_idx, i| {
            const t = &self.targets[target_idx];
            const src = &t.src.screen;
            const dim_primary = src.cursor_shape == .unfocused;
            const later = order[i + 1 ..];
            if (src.cursor_vis) {
                if (self.cursor_root_pos(src.cursor.row, src.cursor.col, t.src, later)) |pos| {
                    if (dim_primary)
                        self.paint_dim_cell(pos.row, pos.col, self.cursor_color)
                    else
                        self.paint_solid_cell(pos.row, pos.col, self.cursor_color);
                }
            }
            for (src.cursor_secondary) |sc|
                if (self.cursor_root_pos(sc.row, sc.col, t.src, later)) |spos|
                    self.paint_dim_cell(spos.row, spos.col, self.secondary_color);
        }
        self.root.cursor_vis = false;
    }

    fn paint_solid_cell(self: *Self, row: u16, col: u16, color: RGB) void {
        const scr = self.root;
        var cell = scr.readCell(col, row) orelse return;
        const old_bg = cell.style.bg;
        cell.style.bg = .{ .rgb = .{ color.r, color.g, color.b } };
        cell.style.fg = old_bg;
        cell.style.reverse = false;
        scr.writeCell(col, row, cell);
    }

    fn paint_dim_cell(self: *Self, row: u16, col: u16, color: RGB) void {
        const scr = self.root;
        var cell = scr.readCell(col, row) orelse return;
        cell.style.bg = switch (cell.style.bg) {
            .rgb => |bg| .{ .rgb = .{
                @intCast((@as(u16, color.r) + @as(u16, bg[0])) / 2),
                @intCast((@as(u16, color.g) + @as(u16, bg[1])) / 2),
                @intCast((@as(u16, color.b) + @as(u16, bg[2])) / 2),
            } },
            else => .{ .rgb = .{ color.r, color.g, color.b } },
        };
        scr.writeCell(col, row, cell);
    }
};

pub fn draw_target(target: *const Layer.Target) void {
    if (target.x >= target.dst.width) return;
    if (target.y >= target.dst.height) return;

    const src_h: i32 = @intCast(target.src.screen.height);
    const src_w: i32 = @intCast(target.src.screen.width);

    const dst_dim_y: i32 = @intCast(target.dst.height);
    const dst_dim_x: i32 = @intCast(target.dst.width);
    const dst_y = target.y;
    const dst_x = target.x;

    var cx0: i32 = 0;
    var cy0: i32 = 0;
    var cx1: i32 = dst_dim_x;
    var cy1: i32 = dst_dim_y;
    if (target.clip) |c| {
        const cell = Layer.cell_size_px(target.dst.screen) orelse Layer.CellSize{ .w = 1, .h = 1 };
        const cw: i32 = @max(1, cell.w);
        const ch: i32 = @max(1, cell.h);
        cx0 = @max(cx0, @divFloor(c.x, cw));
        cy0 = @max(cy0, @divFloor(c.y, ch));
        cx1 = @min(cx1, @divFloor(c.x + c.w, cw));
        cy1 = @min(cy1, @divFloor(c.y + c.h, ch));
    }

    var src_row: i32 = 0;
    while (src_row < src_h) : (src_row += 1) {
        const row = dst_y + src_row;
        if (row >= dst_dim_y) break;
        if (row < cy0 or row >= cy1) continue;

        const col_start = @max(dst_x, cx0);
        const col_end = @min(@min(dst_x + src_w, dst_dim_x), cx1);
        if (col_end <= col_start) continue;
        const w: usize = @intCast(col_end - col_start);

        const src_row_offset = src_row * src_w;
        const dst_row_offset = row * @as(i32, @intCast(target.dst.screen.width));
        const src_col = col_start - dst_x; // column offset into the source row
        const dst_slice = target.dst.screen.buf[@intCast(dst_row_offset + col_start)..][0..w];
        const src_slice = target.src.screen.buf[@intCast(src_row_offset + src_col)..][0..w];
        switch (target.blend) {
            .src_over => for (dst_slice, src_slice) |*dst_cell, src_cell|
                blend_cell_src_over(dst_cell, src_cell, target.alpha),
            else => @memcpy(dst_slice, src_slice),
        }
    }
}

fn blend_cell_src_over(dst: *vaxis.Cell, src: vaxis.Cell, alpha: u8) void {
    if (alpha == 0) return;
    if (cell_is_blank(src)) {
        dst.style.fg = blend_color(dst.style.fg, src.style.bg, alpha);
        dst.style.bg = blend_color(dst.style.bg, src.style.bg, alpha);
        dst.style.ul = blend_color(dst.style.ul, src.style.bg, alpha);
    } else {
        dst.* = src;
        dst.style.bg = blend_color(dst.style.bg, src.style.bg, alpha);
    }
}

fn cell_is_blank(cell: vaxis.Cell) bool {
    const g = cell.char.grapheme;
    return g.len == 0 or (g.len == 1 and g[0] == ' ');
}

fn blend_color(base: vaxis.Cell.Color, over: vaxis.Cell.Color, alpha: u8) vaxis.Cell.Color {
    const b = if (base == .rgb) base.rgb else return base;
    const o = if (over == .rgb) over.rgb else return base;
    const inv: u32 = 255 - @as(u32, alpha);
    const a: u32 = alpha;
    return .{ .rgb = .{
        @intCast((@as(u32, b[0]) * inv + @as(u32, o[0]) * a) / 255),
        @intCast((@as(u32, b[1]) * inv + @as(u32, o[1]) * a) / 255),
        @intCast((@as(u32, b[2]) * inv + @as(u32, o[2]) * a) / 255),
    } };
}

pub fn reset_screen_cursors(allocator: std.mem.Allocator, screen: *vaxis.Screen) void {
    screen.cursor_vis = false;
    if (screen.cursor_secondary.len > 0) {
        allocator.free(screen.cursor_secondary);
        screen.cursor_secondary = &.{};
    }
}

pub fn build_draw_order(allocator: std.mem.Allocator, targets: []const Layer.Target) []u32 {
    const order = allocator.alloc(u32, targets.len) catch @panic("OOM build_draw_order");
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, targets, struct {
        fn lt(t: []const Layer.Target, a: u32, b: u32) bool {
            if (t[a].z_index != t[b].z_index) return @backingInt(t[a].z_index) < @backingInt(t[b].z_index);
            return a > b;
        }
    }.lt);
    return order;
}
