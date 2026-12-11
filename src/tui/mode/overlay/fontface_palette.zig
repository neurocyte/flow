const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const command = @import("command");

const Widget = @import("../../Widget.zig");
const tui = @import("../../tui.zig");
const SessionContext = @import("SessionContext");

pub const Type = @import("palette.zig").Create(@This());

pub const label = "Select font face";
pub const name = " font";
pub const description = "font";
pub const modal_dim = false;
pub const placement = .top_right;

pub const Entry = struct {
    label: []const u8,
};

pub const Match = struct {
    label: []const u8,
    score: i32,
    matches: []const usize,
};

const State = struct { previous_fontface: ?[]const u8 = null };

pub fn deinit(palette: *Type) void {
    if (SessionContext.get(State).previous_fontface) |fontface|
        palette.allocator.free(fontface);
    SessionContext.get(State).previous_fontface = null;
    for (palette.entries.items) |entry|
        palette.allocator.free(entry.label);
}

pub fn load_entries(palette: *Type) !usize {
    var idx: usize = 0;
    SessionContext.get(State).previous_fontface = try palette.allocator.dupe(u8, tui.fontface());
    const fontfaces = try tui.fontfaces(palette.allocator);
    defer palette.allocator.free(fontfaces);
    for (fontfaces) |fontface| {
        idx += 1;
        (try palette.entries.addOne(palette.allocator)).* = .{ .label = fontface };
        if (SessionContext.get(State).previous_fontface) |previous_fontface_| if (std.mem.eql(u8, fontface, previous_fontface_)) {
            palette.initial_selected = idx;
        };
    }
    return 0;
}

pub fn add_list_box_entry(palette: *Type, entry: *Entry, matches: ?[]const usize) !void {
    var value: std.Io.Writer.Allocating = .init(palette.allocator);
    defer value.deinit();
    const writer = &value.writer;
    try cbor.writeValue(writer, entry.label);
    try cbor.writeValue(writer, matches orelse &[_]usize{});
    try palette.list_box.add_item_with_handler(value.written(), select);
    palette.items += 1;
}

fn select(list_box: **Type.ListBoxType, button: *Type.ButtonType, _: Type.Pos) void {
    var label_: []const u8 = undefined;
    var iter = button.opts.label;
    if (!(cbor.matchString(&iter, &label_) catch false)) return;
    tp.self_pid().send(.{ "cmd", "exit_overlay_mode" }) catch |e| list_box.*.opts.ctx.logger.err("fontface_palette", e);
    tp.self_pid().send(.{ "cmd", "set_fontface", .{label_} }) catch |e| list_box.*.opts.ctx.logger.err("fontface_palette", e);
}

pub fn updated(palette: *Type, button_: ?*Type.ButtonType) !void {
    const button = button_ orelse return cancel(palette, .empty());
    var label_: []const u8 = undefined;
    var iter = button.opts.label;
    if (!(cbor.matchString(&iter, &label_) catch false)) return;
    tp.self_pid().send(.{ "cmd", "set_fontface", .{label_} }) catch |e| palette.logger.err("fontface_palette updated", e);
}

pub fn cancel(palette: *Type, _: command.Context) !void {
    if (SessionContext.get(State).previous_fontface) |prev|
        tp.self_pid().send(.{ "cmd", "set_fontface", .{prev} }) catch |e| palette.logger.err("fontface_palette cancel", e);
}
