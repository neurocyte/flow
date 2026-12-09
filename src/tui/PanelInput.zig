const std = @import("std");
const tp = @import("thespian");
const command = @import("command");
const keybind = @import("keybind");

const MouseEvent = @import("MouseEvent");

const tui = @import("tui.zig");
const Widget = @import("Widget.zig");
const Panel = @import("Panel.zig");

const Self = @This();

focused: bool = false,
mode: keybind.Mode,

pub fn init(allocator: std.mem.Allocator, mode_name: []const u8) !Self {
    return .{ .mode = try keybind.mode(mode_name, allocator, .{ .insert_command = "do_nothing" }) };
}

pub fn set_mode(self: *Self, allocator: std.mem.Allocator, mode_name: []const u8) !void {
    var mode = try keybind.mode(mode_name, allocator, .{ .insert_command = "do_nothing" });
    std.mem.swap(keybind.Mode, &self.mode, &mode);
    mode.deinit();
}

pub fn deinit(self: *Self, w: Widget) void {
    if (self.focused) tui.release_keyboard_focus(w);
    self.mode.deinit();
}

pub fn focus(self: *Self, w: Widget) void {
    if (self.focused) return;
    self.focused = true;
    if (tui.mini_mode() != null)
        command.executeName("exit_mini_mode", .empty()) catch {};
    if (tui.input_mode_outer() != null)
        command.executeName("exit_overlay_mode", .empty()) catch {};
    tui.set_keyboard_focus(w);
    tui.need_render(@src());
}

pub fn unfocus(self: *Self, w: Widget) void {
    if (!self.focused) return;
    self.focused = false;
    tui.release_keyboard_focus(w);
    tui.need_render(@src());
}

pub fn receive(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    if (!self.focused) return false;
    if (!try m.match(.{ "I", tp.more })) return false;
    _ = try self.mode.bindings.receive(from, m);
    return true; // swallow input
}

pub fn copy_to_clipboard(text: []const u8) void {
    const clipboard = tui.clipboard();
    const owned = clipboard.allocator.dupe(u8, text) catch return;
    clipboard.clear_all();
    clipboard.start_group();
    clipboard.add_chunk(owned);
    tui.clipboard_send_to_system() catch {};
}

pub fn receive_mouse(panel: anytype, m: tp.message) error{Exit}!bool {
    var coord: MouseEvent.Coord = undefined;
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.left, tp.any, tp.any })) {
        panel.focus();
        return false;
    }
    if (!try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.right, tp.extract(&coord), tp.more })) return false;
    open_context_menu(panel, coord);
    return true;
}

pub fn open_context_menu(panel: anytype, coord: MouseEvent.Coord) void {
    const T = @typeInfo(@TypeOf(panel)).pointer.child;
    panel.focus();
    const cell = coord.to_cell(.{ .cell_width = panel.plane.cell_x(), .cell_height = panel.plane.cell_y() });
    tui.open_menu(Panel.context_menu(T), .below(.{ .y = cell.row, .x = cell.col }), null) catch |e|
        std.log.err("panel menu: {t}", .{e});
}
