const std = @import("std");
const cbor = @import("cbor");
const Buffer = @import("Buffer.zig");
const SmallRaw = @import("cbor_sso").SmallRaw;
const Cursor = @import("Cursor.zig");
const Selection = @import("Selection.zig");

cursor: Cursor = Cursor{},
selection: ?Selection = null,
meta: SmallRaw = .empty,

pub const List = std.ArrayList(?Self);
const Self = @This();

pub inline fn invalid() Self {
    return .{ .cursor = Cursor.invalid() };
}

pub inline fn reset(self: *Self) void {
    self.* = .{};
}

pub fn enable_selection(self: *Self) *Selection {
    self.selection = self.to_selection();
    return if (self.selection) |*sel| sel else unreachable;
}

pub fn set_meta_fixed(self: *Self, value: anytype) void {
    self.meta = SmallRaw.init_fixed(value) catch .empty;
}

pub fn match_meta(self: *const Self, pattern: anytype) bool {
    return cbor.match(self.meta.raw().bytes, pattern) catch false;
}

pub fn to_selection(self: *const Self) Selection {
    return if (self.selection) |sel| sel else Selection.from_cursor(&self.cursor);
}

pub fn disable_selection(self: *Self) void {
    self.selection = null;
}

pub fn check_selection(self: *Self) void {
    if (self.selection) |sel| if (sel.empty()) {
        self.disable_selection();
    };
}

pub fn expand_selection_to_line(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) *Selection {
    const sel = self.enable_selection();
    sel.normalize();
    sel.begin.move_begin();
    if (!(sel.end.row > sel.begin.row and sel.end.col == 0)) {
        sel.end.move_end(root, metrics);
        sel.end.move_right(root, metrics) catch {};
    }
    return sel;
}

pub fn write(self: *const Self, writer: *std.Io.Writer) !void {
    try cbor.writeArrayHeader(writer, 2);
    try self.cursor.write(writer);
    if (self.selection) |sel| {
        try sel.write(writer);
    } else {
        try cbor.writeValue(writer, null);
    }
}

pub fn extract(self: *Self, iter: *[]const u8) !bool {
    var iter2 = iter.*;
    const len = cbor.decodeArrayHeader(&iter2) catch return false;
    if (len != 2) return false;
    if (!try self.cursor.extract(&iter2)) return false;
    var iter3 = iter2;
    if (try cbor.matchValue(&iter3, cbor.null_)) {
        iter2 = iter3;
    } else {
        iter3 = iter2;
        var sel: Selection = .{};
        if (!try sel.extract(&iter3)) return false;
        self.selection = sel;
        iter2 = iter3;
    }
    iter.* = iter2;
    return true;
}

pub fn nudge_insert(self: *Self, nudge: Buffer.Nudge) void {
    const sel = if (self.selection) |*sel_| sel_ else return self.cursor.nudge_insert(nudge);
    const at_end = self.cursor.eql(sel.end);
    const at_begin = self.cursor.eql(sel.begin);
    sel.nudge_insert(nudge);
    const edge = if (at_end) sel.end else if (at_begin) sel.begin else return self.cursor.nudge_insert(nudge);
    if (edge.eql(self.cursor)) return;
    self.cursor = .{ .row = edge.row, .col = edge.col, .target = edge.col };
}

pub fn nudge_delete(self: *Self, nudge: Buffer.Nudge) bool {
    if (self.selection) |*sel_|
        if (!sel_.nudge_delete(nudge))
            return false;
    return self.cursor.nudge_delete(nudge);
}

pub fn is_cursor_only(self: *const Self) bool {
    return if (self.selection) |sel| sel.empty() else true;
}

pub fn merge(self: *Self, other: Selection) bool {
    if (self.selection) |*sel_| {
        if (sel_.merge(other)) {
            self.cursor = sel_.end;
            return true;
        }
    }
    return self.cursor.within(other);
}
