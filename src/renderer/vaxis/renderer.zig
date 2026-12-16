const std = @import("std");
const root = @import("root");
const cbor = @import("cbor");
const log = @import("log");
const Style = @import("theme").Style;
const Color = @import("theme").Color;
const ColorScheme = @import("theme").Type;
pub const vaxis = @import("vaxis");
const input = @import("input");
const MouseEvent = @import("MouseEvent");
const builtin = @import("builtin");
const RGB = @import("color").RGB;
const crash = @import("crash");

pub const Plane = @import("Plane.zig");
pub const Layer = @import("Layer.zig");
pub const Cell = @import("Cell.zig");
pub const CursorShape = vaxis.Cell.CursorShape;
pub const MouseCursorShape = vaxis.Mouse.Shape;

pub const style = @import("style.zig").StyleBits;
pub const styles = @import("style.zig");
pub const GraphemeCache = @import("GraphemeCache.zig");
pub const compose = @import("compose.zig");

const Self = @This();
pub const renderer_name = "terminal";
pub const log_name = "vaxis";

pub const needs_main_thread = false;
pub fn run_main_thread() void {}
pub fn cancel_main_thread() void {}

allocator: std.mem.Allocator,

tty: vaxis.Tty,
vx: vaxis.Vaxis,
tty_buffer: []u8,
cache_storage: *GraphemeCache.Storage,
targets: std.ArrayList(Layer.Target) = .empty,
crash_cleanup: ?crash.CleanupHandle = null,
last_cursor: ?LastCursor = null,

no_alternate: bool,
config_enable_terminal_cursor: bool,
cursor_color: RGB = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF },
secondary_color: RGB = .{ .r = 0x80, .g = 0x80, .b = 0x80 },
terminal_primary_uses_secondary_color: bool = false,
enable_sgr_pixel_mode_support: bool = true,
event_buffer: std.Io.Writer.Allocating,
input_buffer: std.Io.Writer.Allocating,
mods: vaxis.Key.Modifiers = .{},
key_mods: MouseEvent.Modifiers = .{},
last_mouse: ?MouseEvent.Event = null,
held_button: MouseEvent.Button = .none,
queries_done: bool,
paste_queries: std.ArrayList(PasteQuery) = .empty,

bracketed_paste: bool = false,
bracketed_paste_buffer: std.Io.Writer.Allocating,

handler_ctx: *anyopaque,
dispatch_input: ?*const fn (ctx: *anyopaque, cbor_msg: []const u8) void = null,
dispatch_mouse: ?*const fn (ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void = null,
dispatch_mouse_drag: ?*const fn (ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void = null,
dispatch_event: ?*const fn (ctx: *anyopaque, cbor_msg: []const u8) void = null,

logger: log.Logger,

loop: Loop,

const PasteQuery = enum { clipboard, primary_selection };
const max_paste_queries = 16;

pub const Error = error{
    UnexpectedRendererEvent,
    OutOfMemory,
    IntegerTooLarge,
    IntegerTooSmall,
    InvalidType,
    TooShort,
    Utf8CannotEncodeSurrogateHalf,
    CodepointTooLarge,
    TtyInitError,
    TtyWriteError,
    InvalidFloatType,
    InvalidArrayType,
    InvalidPIntType,
    JsonIncompatibleType,
    NotAnObject,
    BadArrayAllocExtract,
    InvalidMapType,
    InvalidUnion,
    WriteFailed,
} || std.Thread.SpawnError;

pub fn init(allocator: std.mem.Allocator, handler_ctx: *anyopaque, no_alternate: bool, enable_terminal_cursor: bool, _: *const fn (ctx: *anyopaque) void) Error!Self {
    const opts: vaxis.Vaxis.Options = .{
        .kitty_keyboard_flags = .{
            .disambiguate = true,
            .report_events = true,
            .report_alternate_keys = true,
            .report_all_as_ctl_seqs = true,
            .report_text = true,
        },
        .system_clipboard_allocator = allocator,
    };
    const tty_buffer = try allocator.alloc(u8, 4096);
    return .{
        .allocator = allocator,
        .tty = vaxis.Tty.init(root.get_io(), tty_buffer) catch |e| {
            var stderr_buffer: [1024]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &stderr_buffer);
            stderr_writer.interface.print("\n" ++ root.application_name ++ " ERROR: {s}\n", .{@errorName(e)}) catch {};
            stderr_writer.flush() catch {};
            return error.TtyInitError;
        },
        .tty_buffer = tty_buffer,
        .cache_storage = try allocator.create(GraphemeCache.Storage),
        .vx = try vaxis.init(root.get_io(), allocator, root.get_init().environ_map, opts),
        .no_alternate = no_alternate,
        .config_enable_terminal_cursor = enable_terminal_cursor,
        .event_buffer = .init(allocator),
        .input_buffer = .init(allocator),
        .bracketed_paste_buffer = .init(allocator),
        .handler_ctx = handler_ctx,
        .logger = log.logger(log_name),
        .loop = undefined,
        .queries_done = false,
    };
}

pub fn deinit(self: *Self) void {
    self.allocator.destroy(self.cache_storage);
    if (self.crash_cleanup) |h| {
        crash.remove_cleanup(h);
        self.crash_cleanup = null;
    }
    self.loop.stop();
    self.vx.deinit(self.allocator, self.tty.writer());
    self.tty.deinit();
    self.allocator.free(self.tty_buffer);
    self.bracketed_paste_buffer.deinit();
    self.paste_queries.deinit(self.allocator);
    self.input_buffer.deinit();
    self.event_buffer.deinit();
    self.targets.deinit(self.allocator);
}

pub fn submit_layer(self: *Self, target: Layer.Target) Layer.Handle {
    const handle: Layer.Handle = @fromBackingInt(@intCast(self.targets.items.len));
    if (target.parent) |p| std.debug.assert(@backingInt(p) < @backingInt(handle));
    resolve_layer_origin(self.stdplane(), target.src, target, self.targets.items);
    self.targets.append(self.allocator, target) catch |e| switch (e) {
        error.OutOfMemory => @panic("OOM vaxis.submit_layer"),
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

fn restore_terminal_on_crash(ctx: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.vx.deinit(self.allocator, self.tty.writer());
    self.tty.deinit();
}

pub fn run(self: *Self, render_pid: ?@import("thespian").pid_ref) Error!void {
    _ = render_pid;
    self.vx.sgr = .legacy;
    self.vx.enable_workarounds = true;

    Layer.set_root_caps(&self.vx.caps);

    self.crash_cleanup = crash.add_cleanup(.{ .ctx = self, .func = restore_terminal_on_crash });
    if (!self.no_alternate) self.vx.enterAltScreen(self.tty.writer()) catch return error.TtyWriteError;
    if (builtin.os.tag == .windows) {
        try self.resize(.{ .rows = 25, .cols = 80, .x_pixel = 0, .y_pixel = 0 }); // dummy resize to fully init vaxis
    } else {
        self.sigwinch() catch return error.TtyWriteError;
    }
    self.vx.setBracketedPaste(self.tty.writer(), true) catch return error.TtyWriteError;
    self.vx.queryTerminalSend(self.tty.writer()) catch return error.TtyWriteError;

    if (!self.config_enable_terminal_cursor)
        self.tty.writer().writeAll(vaxis.ctlseqs.hide_cursor) catch return error.TtyWriteError;

    self.loop = Loop.init(&self.tty, &self.vx);
    try self.loop.start();
}

pub fn render(self: *Self, focused: bool) !?i64 {
    _ = focused;
    if (crash.crash_in_progress()) return null;
    var frame = self.compose_frame();
    const order = compose.build_draw_order(self.allocator, frame.targets);
    defer self.allocator.free(order);
    frame.draw(order);

    frame.downgrade_cursor_shape();
    if (self.config_enable_terminal_cursor) {
        frame.paint_unfocused_cell_cursors(order);
        self.apply_terminal_primary_color(frame.propagate_focused_cursors_to_root(order));
    } else {
        frame.paint_all_cell_cursors(order);
    }

    self.last_cursor = if (self.vx.screen.cursor_vis) .{
        .row = self.vx.screen.cursor.row,
        .col = self.vx.screen.cursor.col,
        .shape = self.vx.screen.cursor_shape,
    } else null;
    try self.vx.render(self.tty.writer());
    try self.tty.writer().flush();
    frame.reset_cursors();
    self.targets.clearRetainingCapacity();
    return null;
}

fn compose_frame(self: *Self) compose.Frame {
    return .{
        .allocator = self.allocator,
        .root = &self.vx.screen,
        .targets = self.targets.items,
        .multi_cursor = self.vx.caps.multi_cursor,
        .cursor_color = self.cursor_color,
        .secondary_color = self.secondary_color,
    };
}

pub const LastCursor = struct {
    row: u16,
    col: u16,
    shape: vaxis.Cell.CursorShape,
};

pub const LastFrame = struct {
    screen: *const vaxis.AllocatingScreen,
    cursor: ?LastCursor,
};

pub fn last_frame(self: *const Self) LastFrame {
    return .{ .screen = &self.vx.screen_last, .cursor = self.last_cursor };
}

fn apply_terminal_primary_color(self: *Self, use_secondary: bool) void {
    if (self.terminal_primary_uses_secondary_color == use_secondary) return;
    self.terminal_primary_uses_secondary_color = use_secondary;
    const c = if (use_secondary) self.secondary_color else self.cursor_color;
    self.vx.setTerminalCursorColor(self.tty.writer(), .{ c.r, c.g, c.b }) catch {};
}

pub fn sigwinch(self: *Self) !void {
    if (builtin.os.tag == .windows or self.vx.state.in_band_resize) return;
    try self.resize(try self.tty.getWinsize());
}

fn resize(self: *Self, ws: vaxis.Winsize) error{ TtyWriteError, OutOfMemory, WriteFailed }!void {
    self.vx.resize(self.allocator, self.tty.writer(), ws) catch return error.TtyWriteError;
    self.vx.queueRefresh();
    try self.sync_pixel_mouse();
    if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"resize"}));
}

fn sync_pixel_mouse(self: *Self) error{TtyWriteError}!void {
    if (!self.vx.state.mouse or !self.vx.caps.sgr_pixels) return;
    const pixels = self.vx.screen.width_pix > 0 and self.vx.screen.height_pix > 0;
    if (pixels == self.vx.state.pixel_mouse) return;
    self.vx.state.pixel_mouse = pixels;
    self.logger.print("mouse mode: {s} coordinates", .{if (pixels) "pixel" else "cell"});
    const tty = self.tty.writer();
    tty.writeAll(vaxis.ctlseqs.mouse_reset) catch return error.TtyWriteError;
    tty.writeAll(if (pixels) vaxis.ctlseqs.mouse_set_pixels else vaxis.ctlseqs.mouse_set) catch return error.TtyWriteError;
    tty.flush() catch return error.TtyWriteError;
}

pub fn stop(self: *Self) void {
    _ = self;
}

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

pub fn input_fd_blocking(self: Self) std.posix.fd_t {
    return self.tty.fd.handle;
}

pub fn process_renderer_event(self: *Self, msg: []const u8) Error!void {
    var input_: []const u8 = undefined;
    var text_: []const u8 = undefined;
    if (!try cbor.match(msg, .{ "RDR", cbor.extract(&input_), cbor.extract(&text_) }))
        return error.UnexpectedRendererEvent;
    const text = if (text_.len > 0) text_ else null;
    const event = std.mem.bytesAsValue(vaxis.Event, input_);
    switch (event.*) {
        .key_press => |key__| {
            // The cursor position responses to our explicit width and scaled text queries
            // parse as F3 keys: shift = explicit width (column 2), alt = scaled text
            // (column 3), no modifier = not supported (column 1).
            if (key__.codepoint == vaxis.Key.f3 and !self.queries_done) {
                if (key__.mods.shift) {
                    self.logger.print("explicit width capability detected", .{});
                    self.vx.caps.explicit_width = true;
                    self.vx.caps.unicode = .unicode;
                    self.vx.screen.width_method = self.vx.caps.widthMethod();
                }
                if (key__.mods.alt) {
                    self.logger.print("scaled text capability detected", .{});
                    self.vx.caps.scaled_text = true;
                }
                return;
            }
            const key_ = filter_mods(normalize_shifted_alphas(key__));
            try self.sync_mod_state(key_.codepoint, key_.mods);
            const cbor_msg = try self.fmtmsg(.{
                "I",
                input.event.press,
                key_.codepoint,
                key_.shifted_codepoint orelse key_.codepoint,
                text orelse "",
                @as(u8, @bitCast(key_.mods)),
                key_.base_layout_codepoint orelse 0,
            });
            if (self.bracketed_paste and self.handle_bracketed_paste_input(cbor_msg) catch |e| return self.handle_bracketed_paste_error(e)) {
                // we have stored it to handle on .paste_end, so do nothing more here
            } else if (self.dispatch_input) |f| f(self.handler_ctx, cbor_msg);
            try self.update_key_mods(key_, true);
        },
        .key_release => |key__| {
            const key_ = filter_mods(normalize_shifted_alphas(key__));
            const cbor_msg = try self.fmtmsg(.{
                "I",
                input.event.release,
                key_.codepoint,
                key_.shifted_codepoint orelse key_.codepoint,
                text orelse "",
                @as(u8, @bitCast(key_.mods)),
                key_.base_layout_codepoint orelse 0,
            });
            if (self.bracketed_paste) {} else if (self.dispatch_input) |f| f(self.handler_ctx, cbor_msg);
            try self.update_key_mods(key_, false);
        },
        .mouse => |mouse__| {
            var mouse_ = mouse__;
            if (self.vx.state.pixel_mouse) {
                // translate back to 0,0 coords
                // vaxis translates SGR pixel mode's 1,1 origin coords to 0,0 origin coords,
                // but we translate them back because our preferred terminals (kitty and ghostty)
                // actually send 0,0 origin coordinates
                mouse_.col += 1;
                mouse_.row += 1;
            }

            const mouse = self.vx.translateMouse(mouse_);
            var mouse_mods = self.mods;
            mouse_mods.ctrl = mouse.mods.ctrl;
            mouse_mods.shift = mouse.mods.shift;
            mouse_mods.alt = mouse.mods.alt;
            try self.sync_mod_state(0, mouse_mods);

            const cell = self.cell_size() orelse Layer.CellSize{ .w = 1, .h = 1 };
            const coord = MouseEvent.Cell.from_vaxis(mouse).to_coord(.{ .cell_width = cell.w, .cell_height = cell.h });
            // SGR mouse reports carry no super bit, take it from the key events
            var mods = MouseEvent.Modifiers.from_vaxis(mouse.mods);
            mods.super = self.key_mods.super;
            const button = MouseEvent.Button.from_vaxis(mouse.button);
            switch (mouse.type) {
                .press => switch (button) {
                    .left, .middle, .right => self.held_button = button,
                    else => {},
                },
                .release => self.held_button = .none,
                .motion, .drag => {},
            }
            try self.send_mouse(.{ MouseEvent.Type.from_vaxis(mouse.type), button, coord, mods });
        },
        .mouse_leave => {
            self.last_mouse = null;
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"mouse_leave"}));
        },
        .focus_in => {
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"focus_in"}));
        },
        .focus_out => {
            self.last_mouse = null;
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"focus_out"}));
        },
        .paste_start => try self.handle_bracketed_paste_start(),
        .paste_end => try self.handle_bracketed_paste_end(),
        .paste => {
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "paste_reply", PasteQuery.clipboard, text }));
        },
        .paste_primary => {
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "paste_reply", PasteQuery.primary_selection, text }));
        },
        .color_report => {},
        .xtversion => store_xtversion(text orelse ""),
        .color_scheme => |scheme| {
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "color_scheme", scheme }));
        },
        .winsize => |ws| {
            if (!self.vx.state.in_band_resize) {
                self.vx.state.in_band_resize = true;
                self.logger.print("in band resize capability detected", .{});
            }
            try self.resize(ws);
        },

        .cap_unicode => {
            self.logger.print("unicode capability detected", .{});
            self.vx.caps.unicode = .unicode;
            self.vx.screen.width_method = self.vx.caps.widthMethod();
        },
        .cap_sgr_pixels => {
            self.logger.print("pixel mouse capability detected", .{});
            self.vx.caps.sgr_pixels = self.enable_sgr_pixel_mode_support;
        },
        .cap_da1 => {
            // after startup, each DA1 reply ends one OSC 52 query
            if (self.queries_done) {
                if (self.paste_queries.items.len == 0) return;
                const query = self.paste_queries.orderedRemove(0);
                if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "paste_reply_end", query }));
                return;
            }
            self.queries_done = true;
            self.vx.enableDetectedFeatures(self.tty.writer()) catch |e| self.logger.err("enable features", e);
            self.vx.setMouseMode(self.tty.writer(), true) catch return error.TtyWriteError;
            try self.sync_pixel_mouse();
            self.logger.print("capability queries complete", .{});
            if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{"capability_detection_complete"}));
        },
        .cap_kitty_keyboard => {
            self.logger.print("kitty keyboard capability detected", .{});
            self.vx.caps.kitty_keyboard = true;
        },
        .cap_kitty_graphics => {
            if (!self.vx.caps.kitty_graphics) {
                self.vx.caps.kitty_graphics = true;
            }
        },
        .cap_rgb => {
            self.logger.print("rgb capability detected", .{});
            self.vx.caps.rgb = true;
        },
        .cap_color_scheme_updates => {
            self.logger.print("color scheme updates capability detected", .{});
            self.vx.caps.color_scheme_updates = true;
            self.vx.subscribeToColorSchemeUpdates(self.tty.writer()) catch return error.TtyWriteError;
        },
        .cap_multi_cursor => {
            self.logger.print("multi cursor capability detected", .{});
            self.vx.caps.multi_cursor = true;
        },
    }
}

fn fmtmsg(self: *Self, value: anytype) std.Io.Writer.Error![]const u8 {
    self.event_buffer.clearRetainingCapacity();
    try cbor.writeValue(&self.event_buffer.writer, value);
    return self.event_buffer.written();
}

fn handle_bracketed_paste_input(self: *Self, cbor_msg: []const u8) !bool {
    var keypress: input.Key = undefined;
    var egc_: input.Key = undefined;
    var mods: usize = undefined;
    var text: []const u8 = undefined;
    const writer = &self.bracketed_paste_buffer.writer;
    if (try cbor.match(cbor_msg, .{ "I", cbor.number, cbor.extract(&keypress), cbor.extract(&egc_), cbor.extract(&text), cbor.extract(&mods), cbor.more })) {
        switch (keypress) {
            106 => if (mods == 4) try writer.writeAll("\n") else try writer.writeAll("j"),
            input.key.enter => try writer.writeAll("\n"),
            input.key.tab => try writer.writeAll("\t"),
            else => {
                if (keypress == vaxis.Key.multicodepoint) {
                    try writer.writeAll(text);
                } else if (!input.is_non_input_key(keypress)) {
                    var buf: [6]u8 = undefined;
                    const bytes = try input.ucs32_to_utf8_scalar(egc_, &buf);
                    try writer.writeAll(buf[0..bytes]);
                } else {
                    var buf: [1024]u8 = undefined;
                    self.logger.print("unexpected codepoint in paste event: {s}", .{cbor.toJson(cbor_msg, &buf) catch "cbor.toJson failed"});
                }
            },
        }
        return true;
    }
    return false;
}

fn handle_bracketed_paste_start(self: *Self) !void {
    self.bracketed_paste = true;
    self.bracketed_paste_buffer.clearRetainingCapacity();
}

fn handle_bracketed_paste_end(self: *Self) !void {
    defer {
        self.bracketed_paste_buffer.clearRetainingCapacity();
        self.bracketed_paste = false;
    }
    if (!self.bracketed_paste) return;
    if (self.dispatch_event) |f| f(self.handler_ctx, try self.fmtmsg(.{ "paste", "push", "clipboard", "plain_text_utf8", self.bracketed_paste_buffer.written() }));
}

fn handle_bracketed_paste_error(self: *Self, e: Error) !void {
    self.logger.err("bracketed paste", e);
    self.bracketed_paste_buffer.clearRetainingCapacity();
    self.bracketed_paste = false;
    return e;
}

pub fn cell_size(self: *const Self) ?Layer.CellSize {
    return Layer.cell_size_px(&self.vx.screen);
}

pub fn pixel_mouse(self: *const Self) bool {
    return self.vx.state.pixel_mouse;
}

var xtversion_buffer: [128]u8 = undefined;
var xtversion_len: std.atomic.Value(usize) = .init(0);

fn store_xtversion(text: []const u8) void {
    const len = @min(text.len, xtversion_buffer.len);
    @memcpy(xtversion_buffer[0..len], text[0..len]);
    xtversion_len.store(len, .release);
}

pub fn write_runtime_info(self: *Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const caps = self.vx.caps;
    const xtversion = xtversion_buffer[0..xtversion_len.load(.acquire)];
    try writer.print("xtversion: {s}\n", .{if (xtversion.len > 0) xtversion else "(no reply)"});
    if (builtin.os.tag != .windows)
        try writer.print("term: {s}\n", .{root.get_init().environ_map.get("TERM") orelse "(not set)"});
    try writer.print("sgr: {t}\n", .{self.vx.sgr});
    try writer.print("width-method: {t}\n", .{caps.widthMethod()});
    const info = @typeInfo(@TypeOf(caps)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| if (T == bool)
        try writer.print("{s}: {s}\n", .{ name, if (@field(caps, name)) "yes" else "no" });
}

pub fn set_sgr_pixel_mode_support(self: *Self, enable_sgr_pixel_mode_support: bool) void {
    self.enable_sgr_pixel_mode_support = enable_sgr_pixel_mode_support;
}

pub fn set_terminal_title(self: *Self, text: []const u8) void {
    self.vx.setTitle(self.tty.writer(), text) catch {};
}

pub fn set_terminal_style(self: *Self, style_: Style) void {
    if (style_.fg) |color|
        self.vx.setTerminalForegroundColor(self.tty.writer(), vaxis.Cell.Color.rgbFromUint(@intCast(color.color)).rgb) catch {};
    if (style_.bg) |color|
        self.vx.setTerminalBackgroundColor(self.tty.writer(), vaxis.Cell.Color.rgbFromUint(@intCast(color.color)).rgb) catch {};
}

pub fn set_color_scheme(self: *Self, scheme: ColorScheme) void {
    _ = self;
    _ = scheme;
}

pub fn set_terminal_cursor_color(self: *Self, color: Color) void {
    self.cursor_color = RGB.from_u24(color.color);
    self.vx.setTerminalCursorColor(self.tty.writer(), vaxis.Cell.Color.rgbFromUint(color.color).rgb) catch {};
    self.terminal_primary_uses_secondary_color = false;
}

pub fn set_terminal_secondary_cursor_color(self: *Self, color: Color) void {
    self.secondary_color = RGB.from_u24(color.color);
    self.vx.setTerminalCursorSecondaryColor(self.tty.writer(), vaxis.Cell.Color.rgbFromUint(color.color).rgb) catch {};
    if (self.terminal_primary_uses_secondary_color)
        self.vx.setTerminalCursorColor(self.tty.writer(), vaxis.Cell.Color.rgbFromUint(color.color).rgb) catch {};
}

pub fn set_terminal_working_directory(self: *Self, absolute_path: []const u8) void {
    const hostname = switch (builtin.os.tag) {
        .windows => null,
        else => root.get_init().environ_map.get("HOSTNAME"),
    } orelse null;
    self.vx.setTerminalWorkingDirectory(self.tty.writer(), absolute_path, hostname) catch {};
}

pub fn copy_to_system_clipboard(self: *Self, text: []const u8) void {
    var writer = self.tty.writer();
    self.vx.copyToSystemClipboard(writer, text, self.allocator) catch |e| log.logger(log_name).err("copy_to_system_clipboard", e);
    writer.flush() catch @panic("flush failed");
}

pub fn request_system_clipboard(self: *Self) void {
    self.vx.requestSystemClipboard(self.tty.writer()) catch |e| return log.logger(log_name).err("request_system_clipboard", e);
    self.request_paste_query(.clipboard);
}

pub fn copy_to_primary_selection(self: *Self, text: []const u8) void {
    var writer = self.tty.writer();
    self.vx.copyToPrimarySelection(writer, text, self.allocator) catch |e| log.logger(log_name).err("copy_to_primary_selection", e);
    writer.flush() catch @panic("flush failed");
}

pub fn request_primary_selection(self: *Self) void {
    self.vx.requestPrimarySelection(self.tty.writer()) catch |e| return log.logger(log_name).err("request_primary_selection", e);
    self.request_paste_query(.primary_selection);
}

fn request_paste_query(self: *Self, query: PasteQuery) void {
    // a host that never answers DA1 never ends a query
    if (self.paste_queries.items.len >= max_paste_queries) _ = self.paste_queries.orderedRemove(0);
    self.paste_queries.append(self.allocator, query) catch |e| return log.logger(log_name).err("paste query", e);
    const writer = self.tty.writer();
    writer.writeAll(vaxis.ctlseqs.primary_device_attrs) catch |e| return log.logger(log_name).err("paste query", e);
    writer.flush() catch |e| return log.logger(log_name).err("paste query", e);
}

const win32 = struct {
    const windows = std.os.windows;
    pub extern "user32" fn OpenClipboard(hWndNewOwner: ?windows.HWND) callconv(.winapi) windows.BOOL;
    pub extern "user32" fn CloseClipboard() callconv(.winapi) windows.BOOL;
    pub extern "user32" fn SetClipboardData(uFormat: windows.UINT, hMem: windows.HANDLE) callconv(.winapi) ?windows.HANDLE;
    pub extern "user32" fn GetClipboardData(uFormat: windows.UINT) callconv(.winapi) ?windows.HANDLE;
    pub extern "user32" fn EmptyClipboard() windows.BOOL;
    pub extern "kernel32" fn GlobalAlloc(flags: c_int, size: usize) ?windows.HANDLE;
    pub extern "kernel32" fn GlobalFree(hMem: windows.HANDLE) windows.BOOL;
    pub extern "kernel32" fn GlobalLock(hMem: windows.HANDLE) ?windows.LPVOID;
    pub extern "kernel32" fn GlobalUnlock(hMem: windows.HANDLE) windows.BOOL;
    const CF_UNICODETEXT = @as(c_int, 13);
    const GMEM_MOVEABLE = @as(c_int, 2);
};

/// Windows apps expect CRLF line ends in clipboard text. An existing CRLF stays as it is.
fn lf_to_crlf(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var lone_lf: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\n' and (i == 0 or text[i - 1] != '\r')) lone_lf += 1;
    }
    const out = try allocator.alloc(u8, text.len + lone_lf);
    var n: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\n' and (i == 0 or text[i - 1] != '\r')) {
            out[n] = '\r';
            n += 1;
        }
        out[n] = c;
        n += 1;
    }
    return out;
}

pub fn copy_to_windows_clipboard(text: []const u8) !void {
    const a = root.get_init().gpa;
    const crlf_text = try lf_to_crlf(a, text);
    defer a.free(crlf_text);
    const utf16 = try std.unicode.utf8ToUtf16LeAllocZ(a, crlf_text);
    defer a.free(utf16[0 .. utf16.len + 1]);

    const bytes = (utf16.len + 1) * @sizeOf(u16);
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, bytes) orelse return error.GlobalAllocFalied;
    const data: [*c]u16 = @ptrCast(@alignCast(win32.GlobalLock(mem) orelse return error.ClipboardDataLockFailed));
    @memcpy(data[0..utf16.len], utf16[0..utf16.len]);
    data[utf16.len] = 0;
    _ = win32.GlobalUnlock(mem);

    if (win32.OpenClipboard(null) == .FALSE) {
        _ = win32.GlobalFree(mem);
        return error.OpenClipBoardFailed;
    }
    defer _ = win32.CloseClipboard();

    _ = win32.EmptyClipboard();
    if (win32.SetClipboardData(win32.CF_UNICODETEXT, mem) == null) {
        _ = win32.GlobalFree(mem);
    }
}

pub fn request_windows_clipboard(allocator: std.mem.Allocator) ![]u8 {
    if (win32.OpenClipboard(null) == .FALSE)
        return error.OpenClipBoardFailed;
    defer _ = win32.CloseClipboard();

    const mem = win32.GetClipboardData(win32.CF_UNICODETEXT) orelse return error.ClipboardDataRetrievalFailed;
    const data: [*:0]const u16 = @ptrCast(@alignCast(win32.GlobalLock(mem) orelse return error.ClipboardDataLockFailed));
    defer _ = win32.GlobalUnlock(mem);
    const utf16 = std.mem.span(data);

    return std.unicode.utf16LeToUtf8Alloc(allocator, utf16);
}

pub fn request_mouse_cursor(self: *Self, shape: MouseCursorShape, push_or_pop: bool) void {
    if (push_or_pop) self.vx.setMouseShape(shape) else self.vx.setMouseShape(.default);
}

pub fn request_mouse_cursor_text(self: *Self, push_or_pop: bool) void {
    if (push_or_pop) self.vx.setMouseShape(.text) else self.vx.setMouseShape(.default);
}

pub fn request_mouse_cursor_pointer(self: *Self, push_or_pop: bool) void {
    if (push_or_pop) self.vx.setMouseShape(.pointer) else self.vx.setMouseShape(.default);
}

pub fn request_mouse_cursor_default(self: *Self, push_or_pop: bool) void {
    if (push_or_pop) self.vx.setMouseShape(.default) else self.vx.setMouseShape(.default);
}

fn sync_mod_state(self: *Self, keypress: u32, modifiers: vaxis.Key.Modifiers) !void {
    if (modifiers.ctrl and !self.mods.ctrl and !(keypress == input.key.left_control or keypress == input.key.right_control))
        try self.send_sync_key(input.event.press, input.key.left_control, "", modifiers);
    if (!modifiers.ctrl and self.mods.ctrl and !(keypress == input.key.left_control or keypress == input.key.right_control))
        try self.send_sync_key(input.event.release, input.key.left_control, "", modifiers);
    if (modifiers.alt and !self.mods.alt and !(keypress == input.key.left_alt or keypress == input.key.right_alt))
        try self.send_sync_key(input.event.press, input.key.left_alt, "", modifiers);
    if (!modifiers.alt and self.mods.alt and !(keypress == input.key.left_alt or keypress == input.key.right_alt))
        try self.send_sync_key(input.event.release, input.key.left_alt, "", modifiers);
    if (modifiers.shift and !self.mods.shift and !(keypress == input.key.left_shift or keypress == input.key.right_shift))
        try self.send_sync_key(input.event.press, input.key.left_shift, "", modifiers);
    if (!modifiers.shift and self.mods.shift and !(keypress == input.key.left_shift or keypress == input.key.right_shift))
        try self.send_sync_key(input.event.release, input.key.left_shift, "", modifiers);
    self.mods = modifiers;
}

fn send_mouse(self: *Self, event: MouseEvent.Event) !void {
    self.last_mouse = event;
    const coord = event[2];
    const mouse_msg = try self.fmtmsg(event);
    switch (event[0]) {
        .drag => if (self.dispatch_mouse_drag) |f|
            f(self.handler_ctx, coord, mouse_msg),
        else => if (self.dispatch_mouse) |f|
            f(self.handler_ctx, coord, mouse_msg),
    }
}

fn update_key_mods(self: *Self, key_: vaxis.Key, pressed: bool) !void {
    var mods: MouseEvent.Modifiers = .{
        .shift = key_.mods.shift,
        .alt = key_.mods.alt,
        .ctrl = key_.mods.ctrl,
        .super = key_.mods.super,
    };
    switch (key_.codepoint) {
        input.key.left_shift, input.key.right_shift => mods.shift = pressed,
        input.key.left_alt, input.key.right_alt => mods.alt = pressed,
        input.key.left_control, input.key.right_control => mods.ctrl = pressed,
        input.key.left_super, input.key.right_super => mods.super = pressed,
        else => return,
    }
    self.key_mods = mods;
    const last = self.last_mouse orelse return;
    if (last[3] == mods) return;
    try self.send_mouse(if (self.held_button != .none)
        .{ .drag, self.held_button, last[2], mods }
    else
        .{ .motion, .none, last[2], mods });
}

fn send_sync_key(self: *Self, event: input.Event, keypress: u32, key_string: []const u8, modifiers: vaxis.Key.Modifiers) !void {
    if (self.dispatch_input) |f| f(
        self.handler_ctx,
        try self.fmtmsg(.{
            "I",
            event,
            keypress,
            keypress,
            key_string,
            @as(u8, @bitCast(modifiers)),
            @as(u21, 0),
        }),
    );
}

fn filter_mods(key_: vaxis.Key) vaxis.Key {
    var key__ = key_;
    key__.mods = .{
        .shift = key_.mods.shift,
        .alt = key_.mods.alt,
        .ctrl = key_.mods.ctrl,
        .super = key_.mods.super,
        .hyper = key_.mods.hyper,
        .meta = key_.mods.meta,
    };
    return key__;
}

fn normalize_shifted_alphas(key_: vaxis.Key) vaxis.Key {
    if (!key_.mods.shift) return key_;
    var key = key_;
    const shifted_codepoint = key.shifted_codepoint orelse key.codepoint;
    const base_layout_codepoint = key.base_layout_codepoint orelse key.codepoint;
    if (shifted_codepoint == base_layout_codepoint and 'a' <= shifted_codepoint and shifted_codepoint <= 'z')
        key.shifted_codepoint = shifted_codepoint - 0x20;
    return key;
}

const Loop = struct {
    tty: *vaxis.Tty,
    vaxis: *vaxis.Vaxis,
    pid: tp.pid,

    thread: ?std.Thread = null,
    should_quit: bool = false,

    const tp = @import("thespian");

    pub fn init(tty: *vaxis.Tty, vaxis_: *vaxis.Vaxis) Loop {
        return .{
            .tty = tty,
            .vaxis = vaxis_,
            .pid = tp.self_pid().clone(),
        };
    }

    pub fn deinit(self: *Loop) void {
        self.pid.deinit();
    }

    /// spawns the input thread to read input from the tty
    pub fn start(self: *Loop) std.Thread.SpawnError!void {
        if (self.thread) |_| return;
        self.thread = try std.Thread.spawn(.{}, Loop.ttyRun, .{self});
    }

    /// stops reading from the tty.
    pub fn stop(self: *Loop) void {
        self.should_quit = true;
        // trigger a read
        self.vaxis.deviceStatusReport(self.tty.writer()) catch {};

        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
            self.should_quit = false;
        }
    }

    fn postEvent(self: *Loop, event: vaxis.Event) void {
        var text: []const u8 = "";
        var free_text: bool = false;
        switch (event) {
            .key_press => |key_| {
                if (key_.text) |text_| text = text_;
            },
            .key_release => |key_| {
                if (key_.text) |text_| text = text_;
            },
            .paste, .paste_primary, .xtversion => |text_| {
                text = text_;
                free_text = true;
            },
            else => {},
        }
        self.pid.send(.{ "RDR", std.mem.asBytes(&event), text }) catch @panic("send RDR event failed");
        if (free_text)
            self.vaxis.opts.system_clipboard_allocator.?.free(text);
    }

    fn ttyRun(self: *Loop) !void {
        switch (builtin.os.tag) {
            .windows => {
                var parser: vaxis.Parser = .{};
                const a = self.vaxis.opts.system_clipboard_allocator orelse @panic("no tty allocator");
                while (!self.should_quit) {
                    self.postEvent(try self.tty.nextEvent(&parser, a));
                }
            },
            else => {
                var parser: vaxis.Parser = .{};

                const a = self.vaxis.opts.system_clipboard_allocator orelse @panic("no tty allocator");

                var buf = try a.alloc(u8, 512);
                defer a.free(buf);
                var n: usize = 0;
                var need_read = false;
                // With kitty keyboard the escape key is CSI 27 u, so a lone ESC at
                // the end of a read is the start of a sequence split across reads.
                var kitty_keyboard = false;

                while (!self.should_quit) {
                    if (n >= buf.len) {
                        const buf_grow = try a.alloc(u8, buf.len * 2);
                        @memcpy(buf_grow[0..buf.len], buf);
                        a.free(buf);
                        buf = buf_grow;
                    }
                    if (n == 0 or need_read) {
                        const n_ = try self.tty.read(buf[n..]);
                        n = n + n_;
                        need_read = false;
                    }
                    const result = if (kitty_keyboard and n == 1 and buf[0] == 0x1b)
                        vaxis.Parser.Result{ .event = null, .n = 0 }
                    else
                        try parser.parse(buf[0..n], a);
                    if (result.n == 0) {
                        need_read = true;
                        continue;
                    }
                    if (result.event) |event| {
                        if (event == .cap_kitty_keyboard) kitty_keyboard = true;
                        self.postEvent(event);
                    }
                    if (result.n < n) {
                        const buf_move = try a.alloc(u8, buf.len);
                        @memcpy(buf_move[0 .. n - result.n], buf[result.n..n]);
                        a.free(buf);
                        buf = buf_move;
                        n = n - result.n;
                    } else {
                        n = 0;
                    }
                }
            },
        }
    }
};
