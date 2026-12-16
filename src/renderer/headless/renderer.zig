const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const root = @import("soft_root").root;
const Style = @import("theme").Style;
const Color = @import("theme").Color;
const ColorScheme = @import("theme").Type;
const MouseEvent = @import("MouseEvent");
const RGB = @import("color").RGB;
pub const vaxis = @import("vaxis");

const tuirenderer = @import("tuirenderer");
pub const Plane = tuirenderer.Plane;
pub const Layer = tuirenderer.Layer;
pub const Cell = tuirenderer.Cell;
pub const CursorShape = vaxis.Cell.CursorShape;
pub const MouseCursorShape = vaxis.Mouse.Shape;
pub const style = tuirenderer.style;
pub const styles = tuirenderer.styles;
pub const GraphemeCache = tuirenderer.GraphemeCache;
const compose = tuirenderer.compose;

const Self = @This();
pub const renderer_name = "headless";
pub const log_name = "headless";

pub const needs_main_thread = false;
pub fn run_main_thread() void {}
pub fn cancel_main_thread() void {}

pub const default_rows = 25;
pub const default_cols = 80;

allocator: std.mem.Allocator,
vx: vaxis.Vaxis,
cache_storage: *GraphemeCache.Storage,
event_buffer: std.Io.Writer.Allocating,
targets: std.ArrayList(Layer.Target) = .empty,
last_cursor: ?LastCursor = null,
cursor_color: RGB = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF },
secondary_color: RGB = .{ .r = 0x80, .g = 0x80, .b = 0x80 },
clipboard: std.ArrayList(u8) = .empty,
primary_selection: std.ArrayList(u8) = .empty,

handler_ctx: *anyopaque,
dispatch_input: ?*const fn (ctx: *anyopaque, cbor_msg: []const u8) void = null,
dispatch_mouse: ?*const fn (ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void = null,
dispatch_mouse_drag: ?*const fn (ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void = null,
dispatch_event: ?*const fn (ctx: *anyopaque, cbor_msg: []const u8) void = null,

pub const Error = error{
    UnexpectedRendererEvent,
    OutOfMemory,
    IntegerTooLarge,
    IntegerTooSmall,
    InvalidType,
    TooShort,
    Utf8CannotEncodeSurrogateHalf,
    CodepointTooLarge,
    InvalidFloatType,
    InvalidArrayType,
    InvalidPIntType,
    JsonIncompatibleType,
    NotAnObject,
    BadArrayAllocExtract,
    InvalidMapType,
    InvalidUnion,
    WriteFailed,
    VaxisResizeError,
};

pub fn init(
    allocator: std.mem.Allocator,
    handler_ctx: *anyopaque,
    _: bool, // no_alternate
    _: bool, // enable_terminal_cursor
    _: *const fn (ctx: *anyopaque) void, // dispatch_initialized
) Error!Self {
    var vx = try vaxis.init(root.get_io(), allocator, root.get_init().environ_map, .{ .system_clipboard_allocator = allocator });
    vx.caps.unicode = .unicode;
    vx.caps.explicit_width = true;
    vx.caps.multi_cursor = true;
    vx.caps.rgb = true;
    vx.screen.width_method = vx.caps.widthMethod();
    vx.state.in_band_resize = true;
    const cache_storage = try allocator.create(GraphemeCache.Storage);
    cache_storage.* = .{};
    return .{
        .allocator = allocator,
        .vx = vx,
        .cache_storage = cache_storage,
        .event_buffer = .init(allocator),
        .handler_ctx = handler_ctx,
    };
}

pub fn deinit(self: *Self) void {
    var drop: std.Io.Writer.Discarding = .init(&.{});
    self.vx.deinit(self.allocator, &drop.writer);
    self.allocator.destroy(self.cache_storage);
    self.event_buffer.deinit();
    self.targets.deinit(self.allocator);
    self.clipboard.deinit(self.allocator);
    self.primary_selection.deinit(self.allocator);
}

pub fn run(self: *Self, _: ?tp.pid_ref) Error!void {
    Layer.set_root_caps(&self.vx.caps);
    const env = tp.env.get();
    const rows = env.num("rows");
    const cols = env.num("cols");
    try self.set_size(
        if (rows > 0) std.math.lossyCast(u16, rows) else default_rows,
        if (cols > 0) std.math.lossyCast(u16, cols) else default_cols,
    );
    if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"capability_detection_complete"}));
}

fn set_size(self: *Self, rows: u16, cols: u16) Error!void {
    var drop: std.Io.Writer.Discarding = .init(&.{});
    self.vx.resize(self.allocator, &drop.writer, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 }) catch
        return error.VaxisResizeError;
    self.vx.queueRefresh();
}

pub fn resize(self: *Self, rows: u16, cols: u16) Error!void {
    try self.set_size(rows, cols);
    if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"resize"}));
}

pub fn submit_layer(self: *Self, target: Layer.Target) Layer.Handle {
    const handle: Layer.Handle = @fromBackingInt(@intCast(self.targets.items.len));
    if (target.parent) |p| std.debug.assert(@backingInt(p) < @backingInt(handle));
    resolve_layer_origin(self.stdplane(), target.src, target, self.targets.items);
    self.targets.append(self.allocator, target) catch |e| switch (e) {
        error.OutOfMemory => @panic("OOM headless.submit_layer"),
    };
    return handle;
}

fn resolve_layer_origin(std_plane: Plane, layer: *Layer, target: Layer.Target, prior_targets: []const Layer.Target) void {
    const cw = std_plane.cell_x();
    const ch = std_plane.cell_y();
    var dst_x: i32 = 0;
    var dst_y: i32 = 0;
    if (target.parent) |h| {
        const parent_layer = prior_targets[@backingInt(h)].src;
        dst_x, dst_y = parent_layer.global_origin_px();
    }
    layer.origin_px_x = dst_x + target.x * cw + @as(i32, target.xoffset);
    layer.origin_px_y = dst_y + target.y * ch + @as(i32, target.yoffset);
}

pub fn render(self: *Self, _: bool) error{WriteFailed}!?i64 {
    var frame: compose.Frame = .{
        .allocator = self.allocator,
        .root = &self.vx.screen,
        .targets = self.targets.items,
        .multi_cursor = self.vx.caps.multi_cursor,
        .cursor_color = self.cursor_color,
        .secondary_color = self.secondary_color,
    };
    const order = compose.build_draw_order(self.allocator, frame.targets);
    defer self.allocator.free(order);
    frame.draw(order);
    frame.paint_unfocused_cell_cursors(order);
    _ = frame.propagate_focused_cursors_to_root(order);

    self.last_cursor = if (self.vx.screen.cursor_vis) .{
        .row = self.vx.screen.cursor.row,
        .col = self.vx.screen.cursor.col,
        .shape = self.vx.screen.cursor_shape,
    } else null;
    var drop: std.Io.Writer.Discarding = .init(&.{});
    try self.vx.render(&drop.writer);
    frame.reset_cursors();
    self.targets.clearRetainingCapacity();
    return null;
}

pub const LastCursor = tuirenderer.LastCursor;
pub const LastFrame = tuirenderer.LastFrame;

pub fn last_frame(self: *const Self) LastFrame {
    return .{ .screen = &self.vx.screen_last, .cursor = self.last_cursor };
}

pub fn screen_text(self: *const Self, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const screen = &self.vx.screen_last;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (0..screen.height) |row| {
        const line_start = text.items.len;
        for (screen.buf[row * screen.width ..][0..screen.width]) |cell| {
            if (cell.skipped) continue;
            try text.appendSlice(allocator, if (cell.char.items.len > 0) cell.char.items else " ");
        }
        const line = std.mem.trimEnd(u8, text.items[line_start..], " ");
        text.shrinkRetainingCapacity(line_start + line.len);
        try text.append(allocator, '\n');
    }
    return text.toOwnedSlice(allocator);
}

pub fn sigwinch(_: *Self) !void {}

pub fn stop(_: *Self) void {}

pub fn stdplane(self: *Self) Plane {
    const name = "root";
    var plane: Plane = .{
        .window = self.vx.window(),
        .cache = self.cache_storage.cache(),
        .name_buf = undefined,
        .name_len = name.len,
    };
    @memcpy(plane.name_buf[0..name.len], name);
    return plane;
}

fn fmtmsg(self: *Self, value: anytype) std.Io.Writer.Error![]const u8 {
    self.event_buffer.clearRetainingCapacity();
    try cbor.writeValue(&self.event_buffer.writer, value);
    return self.event_buffer.written();
}

pub fn process_renderer_event(self: *Self, msg: []const u8) Error!void {
    {
        var kind: u8 = undefined;
        var codepoint: u21 = undefined;
        var shifted_codepoint: u21 = undefined;
        var text: []const u8 = undefined;
        var mods: u8 = undefined;
        var base_layout_codepoint: u21 = undefined;
        if (try cbor.match(msg, .{
            "RDR",
            "I",
            cbor.extract(&kind),
            cbor.extract(&codepoint),
            cbor.extract(&shifted_codepoint),
            cbor.extract(&text),
            cbor.extract(&mods),
            cbor.extract(&base_layout_codepoint),
        })) {
            const cbor_msg = try self.fmtmsg(.{ "I", kind, codepoint, shifted_codepoint, text, mods, base_layout_codepoint });
            if (self.dispatch_input) |f| f(self.handler_ctx, cbor_msg);
            return;
        }
    }
    {
        var cols: u16 = undefined;
        var rows: u16 = undefined;
        if (try cbor.match(msg, .{ "RDR", "Resize", cbor.extract(&cols), cbor.extract(&rows) }))
            return self.resize(rows, cols);
    }
    {
        var event: MouseEvent.Event = undefined;
        if (try cbor.match(msg, .{ "RDR", cbor.extract(&event) })) {
            const mouse_type, _, const coord, _ = event;
            const mouse_msg = try self.fmtmsg(event);
            switch (mouse_type) {
                .drag => if (self.dispatch_mouse_drag) |f| f(self.handler_ctx, coord, mouse_msg),
                else => if (self.dispatch_mouse) |f| f(self.handler_ctx, coord, mouse_msg),
            }
            return;
        }
    }
    {
        var scroll: MouseEvent.Scroll.Input = undefined;
        if (try cbor.match(msg, .{ "RDR", "scroll_input", cbor.extract(&scroll) })) {
            if (self.dispatch_mouse) |f| f(self.handler_ctx, scroll.coord, try self.fmtmsg(.{ "scroll_input", scroll }));
            return;
        }
    }
    {
        var text: []const u8 = undefined;
        if (try cbor.match(msg, .{ "RDR", "paste", cbor.extract(&text) })) {
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "paste", "push", "clipboard", "plain_text_utf8", text }));
            return;
        }
    }
    return error.UnexpectedRendererEvent;
}

pub fn cell_size(self: *const Self) ?Layer.CellSize {
    return Layer.cell_size_px(&self.vx.screen);
}

pub fn pixel_mouse(_: *const Self) bool {
    return false;
}

pub fn write_runtime_info(self: *Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("screen: {d}x{d}\n", .{ self.vx.screen.width, self.vx.screen.height });
}

pub fn set_sgr_pixel_mode_support(_: *Self, _: bool) void {}
pub fn set_terminal_title(_: *Self, _: []const u8) void {}
pub fn set_terminal_style(_: *Self, _: Style) void {}
pub fn set_color_scheme(_: *Self, _: ColorScheme) void {}
pub fn set_terminal_working_directory(_: *Self, _: []const u8) void {}

pub fn set_terminal_cursor_color(self: *Self, color: Color) void {
    self.cursor_color = RGB.from_u24(color.color);
}

pub fn set_terminal_secondary_cursor_color(self: *Self, color: Color) void {
    self.secondary_color = RGB.from_u24(color.color);
}

pub fn copy_to_system_clipboard(self: *Self, text: []const u8) void {
    store(self.allocator, &self.clipboard, text);
}

pub fn request_system_clipboard(self: *Self) void {
    self.reply_paste("clipboard", self.clipboard.items);
}

pub fn copy_to_primary_selection(self: *Self, text: []const u8) void {
    store(self.allocator, &self.primary_selection, text);
}

pub fn request_primary_selection(self: *Self) void {
    self.reply_paste("primary_selection", self.primary_selection.items);
}

fn store(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) void {
    buf.clearRetainingCapacity();
    buf.appendSlice(allocator, text) catch @panic("OOM headless clipboard");
}

fn reply_paste(self: *Self, source_type: []const u8, text: []const u8) void {
    const f = self.dispatch_event orelse return;
    f(self.handler_ctx, self.fmtmsg(.{ "paste_reply", source_type, text }) catch @panic("OOM headless paste"));
    f(self.handler_ctx, self.fmtmsg(.{ "paste_reply_end", source_type }) catch @panic("OOM headless paste"));
}

pub fn request_mouse_cursor(_: *Self, _: MouseCursorShape, _: bool) void {}
pub fn request_mouse_cursor_text(_: *Self, _: bool) void {}
pub fn request_mouse_cursor_pointer(_: *Self, _: bool) void {}
pub fn request_mouse_cursor_default(_: *Self, _: bool) void {}

const TestEvents = struct {
    messages: std.ArrayList([]u8) = .empty,

    fn record(ctx: *anyopaque, cbor_msg: []const u8) void {
        const self: *TestEvents = @ptrCast(@alignCast(ctx));
        const copy = std.testing.allocator.dupe(u8, cbor_msg) catch @panic("OOM");
        self.messages.append(std.testing.allocator, copy) catch @panic("OOM");
    }

    fn deinit(self: *TestEvents) void {
        for (self.messages.items) |m| std.testing.allocator.free(m);
        self.messages.deinit(std.testing.allocator);
    }
};

fn test_dispatch_initialized(_: *anyopaque) void {}

test "headless renderer: render text and cursor, then read them back" {
    var events: TestEvents = .{};
    defer events.deinit();
    var rdr = try init(std.testing.allocator, &events, false, true, test_dispatch_initialized);
    defer rdr.deinit();
    try rdr.resize(3, 10);

    var plane = rdr.stdplane();
    plane.cursor_move_yx(1, 2);
    _ = try plane.putstr("hello");
    plane.cursor_enable(1, 4, .block);
    _ = try rdr.render(true);

    const text = try rdr.screen_text(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("\n  hello\n\n", text);
    const cursor = rdr.last_frame().cursor orelse return error.NoCursor;
    try std.testing.expectEqual(1, cursor.row);
    try std.testing.expectEqual(4, cursor.col);
}

test "headless renderer: resize changes the size and sends the resize event" {
    var events: TestEvents = .{};
    defer events.deinit();
    var rdr = try init(std.testing.allocator, &events, false, true, test_dispatch_initialized);
    defer rdr.deinit();
    rdr.dispatch_event = TestEvents.record;
    try rdr.resize(25, 80);
    try rdr.process_renderer_event(try test_msg(&.{ "RDR", "Resize", @as(u16, 40), @as(u16, 12) }));

    try std.testing.expectEqual(40, rdr.stdplane().dim_x());
    try std.testing.expectEqual(12, rdr.stdplane().dim_y());
    try std.testing.expectEqual(2, events.messages.items.len);
    for (events.messages.items) |m|
        try std.testing.expect(try cbor.match(m, .{"resize"}));
}

test "headless renderer: the clipboard answers a request with its text" {
    var events: TestEvents = .{};
    defer events.deinit();
    var rdr = try init(std.testing.allocator, &events, false, true, test_dispatch_initialized);
    defer rdr.deinit();
    rdr.dispatch_event = TestEvents.record;
    rdr.copy_to_system_clipboard("yanked");
    rdr.request_system_clipboard();

    try std.testing.expectEqual(2, events.messages.items.len);
    try std.testing.expect(try cbor.match(events.messages.items[0], .{ "paste_reply", "clipboard", "yanked" }));
    try std.testing.expect(try cbor.match(events.messages.items[1], .{ "paste_reply_end", "clipboard" }));
}

test "headless renderer: a key event goes to dispatch_input" {
    var events: TestEvents = .{};
    defer events.deinit();
    var rdr = try init(std.testing.allocator, &events, false, true, test_dispatch_initialized);
    defer rdr.deinit();
    rdr.dispatch_input = TestEvents.record;
    try rdr.process_renderer_event(try test_msg(&.{ "RDR", "I", @as(u8, 1), @as(u21, 'x'), @as(u21, 'x'), "x", @as(u8, 0), @as(u21, 'x') }));

    try std.testing.expectEqual(1, events.messages.items.len);
    try std.testing.expect(try cbor.match(events.messages.items[0], .{ "I", 1, 'x', 'x', "x", 0, 'x' }));
}

var test_msg_buf: [256]u8 = undefined;

fn test_msg(value: anytype) ![]const u8 {
    var writer: std.Io.Writer = .fixed(&test_msg_buf);
    try cbor.writeValue(&writer, value);
    return writer.buffered();
}
