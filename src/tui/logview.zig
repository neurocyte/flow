const eql = @import("std").mem.eql;
const fmt = @import("std").fmt;
const time = @import("std").time;
const Allocator = @import("std").mem.Allocator;
const array_list = @import("std").array_list;
const root = @import("soft_root").root;

const tp = @import("thespian");
const cbor = @import("cbor");
const command = @import("command");

const Plane = @import("renderer").Plane;
const Layer = @import("renderer").Layer;

const Widget = @import("Widget.zig");
const WidgetList = @import("WidgetList.zig");
const Panel = @import("Panel.zig");
const PanelInput = @import("PanelInput.zig");
const Scroller = @import("Scroller.zig");
const ScrollLayer = @import("ScrollLayer.zig");
const tui = @import("tui.zig");
const SessionContext = @import("SessionContext");
const MessageFilter = @import("MessageFilter.zig");

const escape = @import("std").ascii.hexEscape;

pub const name = @typeName(Self);

plane: Plane,
panel_input: PanelInput,
scroller: Scroller = .{ .sticky_end = true, .pixel_offsets = true },
scroll_layer: ScrollLayer = undefined,

const State = struct {
    scroll_layer_id: ?Layer.Id = null,
    persistent_buffer: ?Buffer = null,
    last_count: u64 = 0,

    pub fn deinit(_: *State, _: Allocator) void {
        deinit_persistent_buffer();
    }
};

const Self = @This();

pub const Entry = struct {
    src: []u8,
    msg: []u8,
    time: i64,
    tdiff: i64,
    level: Level,
};
const Buffer = array_list.Managed(Entry);

pub const Level = enum {
    info,
    err,
};

pub const panel_tag = "log";
pub const panel_singleton = true;

pub fn create(allocator: Allocator, parent: Plane, _: command.Context) !Panel {
    const container = try WidgetList.createH(allocator, parent, "log.container", .dynamic);
    errdefer container.deinit(allocator);

    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    self.* = .{
        .plane = try Plane.init(&(Widget.Box{}).opts(name), container.plane),
        .panel_input = try PanelInput.init(allocator, "log"),
    };

    self.scroll_layer = try ScrollLayer.init(allocator, &SessionContext.get(State).scroll_layer_id);
    errdefer self.scroll_layer.deinit();
    try container.add(Widget.to(self));
    try self.scroller.attach_scrollbar(allocator, container, container.plane);
    return Panel.to_hosted(self, container.widget());
}

pub fn panel_title(_: *Self) []const u8 {
    return "Log";
}

pub fn panel_icon(_: *Self) []const u8 {
    return "";
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    self.panel_input.deinit(Widget.to(self));
    self.scroll_layer.deinit();
    self.plane.deinit();
    allocator.destroy(self);
}

pub fn focus(self: *Self) void {
    self.panel_input.focus(Widget.to(self));
}

pub fn unfocus(self: *Self) void {
    self.panel_input.unfocus(Widget.to(self));
}

pub fn receive(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    if (try self.scroller.receive_mouse(m)) return true;
    if (try PanelInput.receive_mouse(self, m)) return true;
    return self.panel_input.receive(from, m);
}

pub fn panel_scroll(self: *Self, action: Panel.ScrollAction) void {
    self.scroller.scroll(action);
}

pub fn panel_copy(_: *Self) void {
    const buffer = if (SessionContext.get(State).persistent_buffer) |*p| p else return;
    var text: @import("std").Io.Writer.Allocating = .init(buffer.allocator);
    defer text.deinit();
    for (buffer.items) |item| text.writer.print("{s}: {s}\n", .{ item.src, item.msg }) catch return;
    PanelInput.copy_to_clipboard(text.written());
}

pub fn panel_clear(_: *Self) void {
    const buffer = if (SessionContext.get(State).persistent_buffer) |*p| p else return;
    for (buffer.items) |item| {
        // free sentinel too
        buffer.allocator.free(item.src.ptr[0 .. item.src.len + 1]);
        buffer.allocator.free(item.msg.ptr[0 .. item.msg.len + 1]);
    }
    buffer.clearRetainingCapacity();
    SessionContext.get(State).last_count = 0;
    tui.need_render(@src());
}

pub fn handle_resize(self: *Self, pos: Widget.Box) void {
    self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
    self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
    self.scroller.set_view(pos, &self.plane);
}

pub fn update(self: *Self) void {
    const count = if (SessionContext.get(State).persistent_buffer) |*p| p.items.len else 0;
    self.scroller.set_content(count);
    self.scroller.update();
}

pub fn render(self: *Self, theme: *const Widget.Theme) bool {
    self.plane.erase();
    self.scroll_layer.prepare(&self.plane, self.scroller.draw_rows(), self.plane.dim_x());
    defer self.scroll_layer.submit(&self.plane, self.scroller.pos(), self.scroller.view_px(), .{});
    const style_normal = theme.panel;
    const style_info: Widget.Theme.Style = .{ .fg = theme.editor_information.fg, .fs = theme.editor_information.fs };
    const style_error: Widget.Theme.Style = .{ .fg = theme.editor_error.fg, .fs = theme.editor_error.fs };
    self.scroll_layer.plane.set_base_style(style_normal);
    self.scroll_layer.plane.erase();
    self.scroll_layer.plane.home();
    const more = self.scroller.render();
    const height = self.scroll_layer.plane.dim_y();
    var first = true;
    const buffer = if (SessionContext.get(State).persistent_buffer) |*p| p else return more;
    const count = buffer.items.len;
    const begin_at = @min(self.scroller.top(), count -| self.scroller.view_rows());
    const end_at = @min(count, begin_at + height);
    for (buffer.items[begin_at..end_at]) |item| {
        if (first) first = false else _ = self.scroll_layer.plane.putstr("\n") catch return more;
        self.output_tdiff(item.tdiff) catch return more;
        self.scroll_layer.plane.set_style(if (item.level == .err) style_error else style_info);
        _ = self.scroll_layer.plane.print("{f}: {f}", .{ escape(item.src, .lower), escape(item.msg, .lower) }) catch {};
        self.scroll_layer.plane.set_style(style_normal);
    }
    if (SessionContext.get(State).last_count > 0 and end_at == count)
        _ = self.scroll_layer.plane.print(" ({})", .{SessionContext.get(State).last_count}) catch {};
    return more;
}

fn output_tdiff(self: *Self, tdiff: i64) !void {
    const msi = @divFloor(tdiff, time.us_per_ms);
    if (msi < 10) {
        const d: f64 = @floatFromInt(tdiff);
        const ms = d / time.us_per_ms;
        _ = try self.scroll_layer.plane.print("{d:6.2} ▏", .{ms});
    } else {
        const ms: u64 = @intCast(msi);
        _ = try self.scroll_layer.plane.print("{d:6} ▏", .{ms});
    }
}

pub fn process_log(m: tp.message) MessageFilter.Error!void {
    var src: []const u8 = undefined;
    var context: []const u8 = undefined;
    var msg: []const u8 = undefined;
    const buffer = get_buffer();
    if (try cbor.match(m.buf, .{ "log", tp.extract(&src), tp.extract(&msg) })) {
        try append(buffer, src, msg, .info);
    } else if (try cbor.match(m.buf, .{ "log", "error", tp.extract(&src), tp.extract(&context), "->", tp.extract(&msg) })) {
        const err_stop = "error.Stop";
        if (eql(u8, msg, err_stop))
            return;
        if (msg.len >= err_stop.len + 1 and eql(u8, msg[0 .. err_stop.len + 1], err_stop ++ "\n"))
            return;
        try append_error(buffer, src, context, msg);
    } else if (try cbor.match(m.buf, .{ "log", tp.extract(&src), tp.more })) {
        try append_json(buffer, src, m);
    }
}

fn append(buffer: *Buffer, src: []const u8, msg: []const u8, level: Level) !void {
    const ts = root.get_now().toMicroseconds();
    const tdiff = if (buffer.getLastOrNull()) |last| ret: {
        if (eql(u8, src, last.src) and eql(u8, msg, last.msg)) {
            SessionContext.get(State).last_count += 1;
            return;
        }
        break :ret ts - last.time;
    } else 0;
    SessionContext.get(State).last_count = 0;
    (try buffer.addOne()).* = .{
        .time = ts,
        .tdiff = tdiff,
        .src = try buffer.allocator.dupeSentinel(u8, src, 0),
        .msg = try buffer.allocator.dupeSentinel(u8, msg, 0),
        .level = level,
    };
}

fn append_error(buffer: *Buffer, src: []const u8, context: []const u8, msg_: []const u8) MessageFilter.Error!void {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var msg: std.Io.Writer.Allocating = .init(arena.allocator());
    defer msg.deinit();
    msg.writer.print("error in {s}: {s}", .{ context, msg_ }) catch {};
    try append(buffer, src, msg.written(), .err);
}

fn append_json(buffer: *Buffer, src: []const u8, m: tp.message) MessageFilter.Error!void {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var sfa_buf: [4096]u8 = undefined;
    var sfa: @import("std").heap.BufferFirstAllocator = .init(&sfa_buf, arena.allocator());
    const msg = try cbor.toJsonAlloc(sfa.allocator(), m.buf);
    try append(buffer, src, msg, .err);
}

pub fn entries() []const Entry {
    return if (SessionContext.get(State).persistent_buffer) |*p| p.items else &.{};
}

fn get_buffer() *Buffer {
    return if (SessionContext.get(State).persistent_buffer) |*p| p else @panic("logview.get_buffer called before init");
}

pub fn init(allocator: Allocator) void {
    if (SessionContext.get(State).persistent_buffer) |_| return;
    SessionContext.get(State).persistent_buffer = Buffer.init(allocator);
}

fn deinit_persistent_buffer() void {
    const buffer = if (SessionContext.get(State).persistent_buffer) |*p| p else return;
    for (buffer.items) |item| {
        // free sentinel too
        buffer.allocator.free(item.src.ptr[0 .. item.src.len + 1]);
        buffer.allocator.free(item.msg.ptr[0 .. item.msg.len + 1]);
    }
    buffer.deinit();
    SessionContext.get(State).persistent_buffer = null;
}
