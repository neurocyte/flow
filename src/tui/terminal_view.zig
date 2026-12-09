const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const tp = @import("thespian");
const cbor = @import("cbor");
const command = @import("command");
const keybind = @import("keybind");
const vaxis = @import("renderer").vaxis;
const root = @import("root");

const Vt = @import("Vt.zig");
const Plane = @import("renderer").Plane;
const Layer = @import("renderer").Layer;
const Widget = @import("Widget.zig");
const Panel = @import("Panel.zig");
const PanelInput = @import("PanelInput.zig");
const Scroller = @import("Scroller.zig");
const ScrollLayer = @import("ScrollLayer.zig");
const Menu = @import("Menu.zig");
const tui = @import("tui.zig");
const input = @import("input");
const MouseEvent = @import("MouseEvent");
const color = @import("color");
const RGB = color.RGB;
const file_link = @import("file_link");
const project_manager = @import("project_manager");

pub const name = @typeName(Self);

const Self = @This();

allocator: Allocator,
plane: Plane,
panel_input: PanelInput,
input_mode: InputMode = .terminal,
scroller: Scroller = .{ .pixel_offsets = true },
layer_box: *tui.WidgetLayerBox,
scroll_layer: ScrollLayer = undefined,
scroll_layer_id: ?Layer.Id = null,
display_top: usize = 0,
display_shift: u16 = 0,
gap_px: u16 = 0,
overdraw_px: u16 = 0,
hover: bool = false,
vt: *Vt,
commands: Commands = undefined,
current: bool = false,
close_vt: bool = false,
close_requested_ms: i64 = 0,

hover_pos: ?Position = null,
last_hover_pos: ?Position = null,
mouse_pos: ?Position = null,
hover_mods: MouseEvent.Modifiers = .{},
link_click_pending: ?Position = null,
link_press: bool = false,
file_link_highlight: ?FileLinkHighlight = null,
file_link_: ?file_link.Dest = null,

selection: ?Selection = null,
selecting: bool = false,
selection_dropped: usize = 0,
selection_gen: usize = 0,
selection_shift: isize = 0,
last_click_ms: i64 = 0,
last_click_pos: Position = .{ .row = 0, .col = 0 },
click_count: u8 = 0,
selection_mode: SelectionMode = .char,
selection_anchor: Position = .{ .row = 0, .col = 0 },
right_press: ?RightPress = null,

const RightPress = struct {
    coord: MouseEvent.Coord,
    dragging: bool = false,
};

const double_click_time_ms = 350;
const CharClass = enum { space, word, other };
const SelectionMode = enum { char, word, line };

const Position = struct { row: usize, col: u16 };
const FileLinkHighlight = struct { row: usize, start_col: u16, end_col: u16 };

const Selection = struct {
    begin: Position,
    end: Position,

    fn ordered(self: @This()) struct { start: Position, end: Position } {
        const a = self.begin;
        const b = self.end;
        const a_first = a.row < b.row or (a.row == b.row and a.col <= b.col);
        return if (a_first) .{ .start = a, .end = b } else .{ .start = b, .end = a };
    }
};

pub const panel_tag = "terminal";

pub const InputMode = enum {
    terminal,
    passthrough,

    fn mode_name(self: InputMode) []const u8 {
        return switch (self) {
            .terminal => "terminal",
            .passthrough => "terminal/passthrough",
        };
    }
};

const close_confirm_ms = 3000;

pub fn create(allocator: Allocator, parent: Plane, vt: *Vt) !Panel {
    const layer = try tui.WidgetLayerBox.create(allocator, parent, .{ .name = "terminal.layer" });
    layer.prepare_resize = stack_above_parent;
    errdefer layer.deinit(allocator);

    var plane = try Plane.init(&(Widget.Box{}).opts(name), layer.inner_plane());
    errdefer plane.deinit();

    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .plane = plane,
        .panel_input = try PanelInput.init(allocator, "terminal"),
        .vt = vt,
        .layer_box = layer,
    };
    self.commands.init_unregistered(self);
    self.scroll_layer = try ScrollLayer.init(allocator, &self.scroll_layer_id);
    errdefer self.scroll_layer.deinit();
    try self.scroller.attach_overlay(allocator, self.plane);
    errdefer self.scroller.deinit();

    layer.set(Widget.to(self));
    layer.ctx = self;
    layer.after_submit = after_layer_submit;
    return Panel.to_hosted(self, layer.widget());
}

fn stack_above_parent(_: ?*anyopaque, layer: *tui.WidgetLayerBox, box: Widget.Box) Widget.Box {
    layer.z_index = if (layer.plane.layer) |l| @fromBackingInt(@intCast(@backingInt(l.z_index) + 1)) else .main;
    return box;
}

pub const panel_menu: Menu = .{ .label = "Terminal", .items = &.{
    .{ .command = .{ .command = "terminal_copy_selection" } },
    .{ .command = .{ .command = "system_paste", .label = "Terminal: Paste" } },
    .separator,
    .{ .command = .{ .command = "terminal_open_file_links" } },
    .{ .command = .{ .command = "terminal_open_last_command_output" } },
    .{ .command = .{ .command = "terminal_open_scrollback_buffer" } },
    .separator,
    .{ .command = .{ .command = "terminal_scroll_previous_command" } },
    .{ .command = .{ .command = "terminal_scroll_next_command" } },
    .separator,
    .{ .command = .{ .command = "terminal_new" } },
    .{ .command = .{ .command = "switch_terminals" } },
    .{ .command = .{ .command = "terminal_kill" } },
} };

pub fn panel_write_state(self: *Self, writer: *std.Io.Writer) error{WriteFailed}!void {
    return self.vt.write_state(writer, tui.config().terminal_persist_scrollback);
}

pub fn panel_restore(allocator: Allocator, parent: Plane, state: []const u8) !Panel {
    const vt = try Vt.restore(root.get_io(), allocator, state);
    errdefer vt.deinit(allocator);
    return create(allocator, parent, vt);
}

pub fn is_vt(self: *Self, vt: *const Vt) bool {
    return self.vt == vt;
}

pub fn panel_set_current(self: *Self, current: bool) void {
    if (current == self.current) return;
    self.current = current;
    if (current) {
        Vt.Manager.set_most_recent(self.vt);
        self.commands.register() catch |e| std.log.err("terminal_view: register commands failed: {}", .{e});
    } else {
        self.commands.unregister();
    }
}

pub fn panel_close(self: *Self) Panel.CloseResult {
    if (self.vt.is_busy()) {
        const now = root.get_now().toMilliseconds();
        if (now - self.close_requested_ms > close_confirm_ms) {
            self.close_requested_ms = now;
            std.log.info("terminal is busy (close again to terminate it)", .{});
            return .vetoed;
        }
    }
    self.close_vt = true;
    return .closed;
}

pub fn panel_title(self: *Self) []const u8 {
    const title = self.get_title();
    return if (title.len > 0) title else "Terminal";
}

pub fn panel_icon(self: *Self) []const u8 {
    if (self.vt.get_profile()) |p| if (p.icon.len > 0) return p.icon;
    return "";
}

pub fn panel_indicator(self: *Self, visibility: Panel.Visibility) Panel.Indicator {
    return switch (self.vt.get_state(visibility)) {
        .idle => .none,
        .alt_screen => .alt_screen,
        .activity => .activity,
        .busy => .busy,
        .blocked => .blocked,
        .bell => .bell,
        .exited => .exited,
        .exited_error => .exited_error,
    };
}

pub fn receive(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    if (try tui.PasteEvent.match(m)) |event| {
        self.paste(event.content);
        return true;
    }
    if (self.vt.vt.mode.mouse == .none and try m.match(.{ "scroll", tp.more }))
        return self.scroller.receive_mouse(m);
    if (try m.match(.{ "H", tp.extract(&self.hover) })) {
        self.apply_mouse_cursor();
        if (!self.hover) {
            self.hover_mods = .{};
            self.mouse_pos = null;
            self.reset_hover_pos();
        }
        tui.need_render(@src());
        return true;
    }
    // Mouse button press - set focus first, then forward to terminal if reporting is on
    {
        var btn: MouseEvent.Button = .none;
        var coord: MouseEvent.Coord = undefined;
        var mods: MouseEvent.Modifiers = .{};
        if (try m.match(.{ MouseEvent.Type.press, tp.extract(&btn), tp.extract(&coord), tp.extract(&mods) }) or
            try m.match(.{ MouseEvent.Type.release, tp.extract(&btn), tp.extract(&coord), tp.extract(&mods) }))
        {
            const button = btn.to_vaxis();
            const is_press = try m.match(.{ MouseEvent.Type.press, tp.more });

            const jump = button == .left and self.link_actions(mods).jump;
            if (button == .left and !is_press and self.link_press) {
                self.link_press = false;
                return true;
            }
            if (jump and is_press) {
                // look up the link under the click, hover may be armed without having resolved it
                const cell = coord.to_cell(self.scroll_layer.geometry(&self.plane));
                if (cell.row >= 0 and cell.col >= 0) {
                    const pos: Position = .{ .row = @intCast(cell.row), .col = @intCast(cell.col) };
                    self.hover_pos = pos;
                    self.last_hover_pos = null;
                    self.reset_file_link();
                    if (self.update_file_link_highlight(true) and self.file_link_ == null) {
                        self.link_click_pending = pos;
                        self.link_press = true;
                        return true;
                    }
                }
            }
            if (jump) if (self.file_link_) |*link| switch (link.*) {
                .file => |*fl| {
                    self.link_press = is_press;
                    if (is_press) navigate_to_file_link(fl);
                    return true;
                },
                .url => |url| {
                    self.link_press = is_press;
                    if (is_press) tui.open_url(url.url);
                    return true;
                },
                .dir => {},
            };

            if (button == .left) {
                if (is_press) {
                    if (self.want_selection(mods)) {
                        _ = tui.set_focus_by_mouse_event();
                        switch (self.next_click(coord)) {
                            1 => self.selection_start(coord),
                            2 => self.select_word(coord),
                            else => self.select_line(coord),
                        }
                        return true;
                    }
                    self.clear_selection();
                } else if (self.selecting) {
                    self.selection_finish();
                    if (self.selection == null and self.click_count == 1 and mods == MouseEvent.Modifiers{})
                        self.prompt_click(coord);
                    return true;
                }
            }
            if (self.selection != null and button == .right) {
                if (is_press) {
                    self.right_press = .{ .coord = coord };
                    return true;
                }
                const press = self.right_press orelse return true;
                self.right_press = null;
                if (press.dragging) {
                    self.selection_extend(coord);
                    self.copy_selection_to_primary();
                } else PanelInput.open_context_menu(self, coord);
                return true;
            }
            if (button == .middle and is_press and self.want_selection(mods)) {
                _ = tui.set_focus_by_mouse_event();
                self.paste_from_primary();
                return true;
            }

            if (is_press and button == .right and !(self.panel_input.focused and self.vt.vt.mode.mouse != .none)) {
                PanelInput.open_context_menu(self, coord);
                return true;
            }

            // Set focus on left/middle/right button press
            if (is_press) switch (button) {
                .left, .middle, .right => switch (tui.set_focus_by_mouse_event()) {
                    .changed => return true,
                    .same, .notfound => {},
                },
                // Scroll wheel: forward to vt if reporting active, else scroll scrollback
                .wheel_up, .wheel_down => if (self.vt.vt.mode.mouse == .none)
                    return self.scroller.receive_mouse(m),
                else => {},
            };
            // Forward to vt if terminal mouse reporting is active
            if (self.panel_input.focused and self.vt.vt.mode.mouse != .none) {
                self.vt.vt.update(.{ .mouse = self.vt_mouse_event(coord, button, mods, if (is_press) .press else .release) }) catch {};
                tui.need_render(@src());
                return true;
            }
            return false;
        }
        // Mouse drag
        if (try m.match(.{ MouseEvent.Type.drag, tp.extract(&btn), tp.extract(&coord), tp.extract(&mods) })) {
            if (self.selecting and btn.to_vaxis() == .left) {
                self.selection_extend(coord);
                return true;
            }
            if (self.selection != null and btn.to_vaxis() == .right) {
                const press = if (self.right_press) |*press| press else return true;
                if (!press.dragging) {
                    if (!self.beyond_drag_tolerance(press.coord, coord)) return true;
                    press.dragging = true;
                }
                self.selection_extend(coord);
                return true;
            }
            if (self.panel_input.focused and self.vt.vt.mode.mouse != .none) {
                self.vt.vt.update(.{ .mouse = self.vt_mouse_event(coord, btn.to_vaxis(), mods, .drag) }) catch {};
                tui.need_render(@src());
                return true;
            }
            return false;
        }
        // Mouse motion (no button held)
        if (try m.match(.{ MouseEvent.Type.motion, tp.any, tp.extract(&coord), tp.extract(&mods) })) {
            self.scroller.overlay_edge_hover(coord, self.plane);
            const cell = coord.to_cell(self.scroll_layer.geometry(&self.plane));
            const hover = self.link_actions(mods).hover;
            if (self.panel_input.focused and self.vt.vt.mode.mouse == .any_event and !(hover and self.vt.vt.isAltScreen())) {
                self.hover_mods = .{};
                self.reset_hover_pos();
                self.vt.vt.update(.{ .mouse = self.vt_mouse_event(coord, .none, mods, .motion) }) catch {};
                tui.need_render(@src());
                return true;
            }
            const pos: ?Position = if (cell.row >= 0 and cell.col >= 0)
                .{ .row = @intCast(cell.row), .col = @intCast(cell.col) }
            else
                null;
            // a modifier change without mouse motion only arms hover
            const moved = !std.meta.eql(pos, self.mouse_pos);
            self.mouse_pos = pos;
            self.hover_mods = mods;
            if (hover) {
                if (moved and pos != null)
                    self.update_hover_pos(@intCast(cell.row), @intCast(cell.col));
            } else {
                self.reset_hover_pos();
            }
            return false;
        }
    }

    if (!(try m.match(.{ "I", tp.more })))
        return false;

    if (!self.panel_input.focused) return false;

    var event: input.Event = 0;
    var keypress: input.Key = 0;
    var keypress_shifted: input.Key = 0;
    var text: []const u8 = "";
    var modifiers: u8 = 0;
    var keypress_base_layout: input.Key = 0;

    if (!try m.match(.{ "I", tp.extract(&event), tp.extract(&keypress), tp.extract(&keypress_shifted), tp.extract(&text), tp.extract(&modifiers), tp.extract(&keypress_base_layout) }))
        return false;

    const divert_to_vt = input.is_modifier(keypress) and self.vt.vt.wantsAllKeys();
    if (!divert_to_vt) {
        if (try self.panel_input.mode.bindings.receive(from, m)) return true;
        if (keybind.key_event_sequence_pending()) return true;
    }

    switch (event) {
        input.event.press, input.event.repeat, input.event.release => {},
        else => return true,
    }
    const is_release = event == input.event.release;
    const key: vaxis.Key = .{
        .codepoint = keypress,
        .shifted_codepoint = if (keypress_shifted != keypress) keypress_shifted else null,
        .base_layout_codepoint = if (keypress_base_layout != 0 and keypress_base_layout != keypress) keypress_base_layout else null,
        .mods = @bitCast(modifiers),
        .text = if (text.len > 0) text else null,
    };
    if (!is_release) {
        if (self.vt.process_exited) {
            if (keypress == input.key.enter and key.mods.shift) {
                self.vt.restart_shell() catch |e|
                    std.log.err("terminal_view: shell restart failed: {}", .{e});
                tui.need_render(@src());
                return true;
            }
            if (keypress == input.key.enter) {
                self.vt.re_run_cmd() catch |e|
                    std.log.err("terminal_view: restart failed: {}", .{e});
                tui.need_render(@src());
                return true;
            }
            if (keypress == input.key.escape or (keypress == 'd' and key.mods.ctrl)) {
                tp.self_pid().send(.{ "cmd", "close_terminal", .{@intFromPtr(self.vt)} }) catch {};
                return true;
            }
        }
        if (!input.is_modifier(keypress)) {
            _ = self.vt.scroll_to_bottom();
            if (tui.config().terminal_selection_clear_on_typing or keypress == input.key.escape)
                self.clear_selection();
        }
    }
    self.vt.vt.update(switch (event) {
        input.event.release => .{ .key_release = key },
        input.event.repeat => .{ .key_repeat = key },
        else => .{ .key_press = key },
    }) catch |e|
        std.log.err("terminal_view: input failed: {}", .{e});
    if (!is_release and !input.is_modifier(keypress)) self.vt.block_render_for_output();
    tui.need_render(@src());
    return true;
}

pub fn toggle_focus(self: *Self) void {
    if (self.panel_input.focused) self.unfocus() else self.focus();
}

pub fn get_title(self: *Self) []const u8 {
    return self.vt.get_title();
}

pub fn set_input_mode(self: *Self, mode: InputMode) !void {
    try self.panel_input.set_mode(self.allocator, mode.mode_name());
    self.input_mode = mode;
    switch (mode) {
        .passthrough => std.log.scoped(.terminal).warn("passthrough mode on", .{}),
        .terminal => std.log.scoped(.terminal).warn("passthrough mode off", .{}),
    }
}

pub fn focus(self: *Self) void {
    self.panel_input.focus(Widget.to(self));
}

pub fn unfocus(self: *Self) void {
    if (!self.panel_input.focused) return;
    self.reset_hover_pos();
    self.reset_file_link();
    self.panel_input.unfocus(Widget.to(self));
}

fn set_file_link(self: *Self, link: file_link.Dest, hl: FileLinkHighlight) error{OutOfMemory}!void {
    self.reset_file_link();
    self.file_link_ = try link.dupe(self.allocator);
    self.file_link_highlight = hl;
}

fn reset_file_link(self: *Self) void {
    if (self.file_link_) |link| link.deinit(self.allocator);
    self.file_link_ = null;
    self.file_link_highlight = null;
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    self.reset_file_link();
    if (self.vt.process_exited or self.close_vt) self.vt.deinit(allocator);
    self.panel_input.deinit(Widget.to(self));
    if (self.current) self.commands.unregister();
    self.scroller.deinit();
    self.scroll_layer.deinit();
    self.plane.deinit();
    allocator.destroy(self);
}

pub fn shutdown_all() void {
    Vt.Manager.shutdown_all();
}

pub fn render(self: *Self, theme: *const Widget.Theme) bool {
    self.vt.clear_activity();

    // Update the terminal's fg/bg color cache from the current theme so that
    // OSC 10/11 colour queries return accurate values.
    if (theme.editor.fg) |fg| self.vt.vt.fg_color = color.u24_to_u8s(fg.color);
    if (theme.editor.bg) |bg| self.vt.vt.bg_color = color.u24_to_u8s(bg.color);
    // Sync themes ANSI colours unless overridden by the terminal application.
    @memcpy(self.vt.vt.palette_default[0..16], &theme.ansi_palette);
    if (!self.vt.vt.palette_modified)
        @memcpy(self.vt.vt.palette[0..16], &theme.ansi_palette);
    // Propagate color scheme so apps can query or subscribe to it.
    self.vt.vt.setColorScheme(switch (theme.type) {
        .dark => .dark,
        .light => .light,
    });

    const widget_plane = self.plane;
    defer self.plane = widget_plane;
    self.layer_box.layer.background = if (theme.editor.bg) |bg| bg.color else null;
    self.plane.erase();
    self.scroll_layer.prepare(&widget_plane, widget_plane.dim_y() + Vt.Terminal.max_top_rows, widget_plane.dim_x());
    self.plane = self.scroll_layer.plane;

    // Blit the terminal's front screen into our vaxis.Window.
    // erase first to drop cells that reference graphemes in the front screen
    self.plane.erase();
    const focused_view = self.panel_input.focused and tui.terminal_has_focus();
    self.vt.vt.draw(self.plane.window, focused_view) catch |e| {
        std.log.err("terminal_view: draw failed: {}", .{e});
    };
    if (!focused_view) self.plane.window.setCursorShape(.unfocused);

    // Resolve colour indices against the terminal's palette.
    {
        const palette = &self.vt.vt.palette;
        const win = self.plane.window;
        const scr = win.screen;
        const y_off: usize = @intCast(win.y_off);
        const x_off: usize = @intCast(win.x_off);
        for (0..win.height) |row| {
            const row_base = (y_off + row) * scr.width + x_off;
            if (row_base >= scr.buf.len) break;
            const row_end = @min(row_base + win.width, scr.buf.len);
            for (scr.buf[row_base..row_end]) |*cell| {
                resolve_color(&cell.style.fg, palette);
                resolve_color(&cell.style.bg, palette);
                resolve_color(&cell.style.ul, palette);
            }
        }
    }

    self.update_display_top();
    if (self.link_click_pending) |pos| self.open_pending_link_click(pos);
    _ = self.update_file_link_highlight(false);
    self.render_file_link_highlight(theme);
    self.render_selection(theme);

    if (self.hover) self.apply_mouse_cursor();

    self.plane = widget_plane;
    const more = self.scroller.render();
    return self.scroller.render_overlay(theme, &self.plane) or more;
}

fn update_display_top(self: *Self) void {
    const frame = self.vt.vt.frameView();
    self.display_top = frame.history -| frame.scroll_offset -| frame.top_rows;
    const ch: i64 = @intCast(@max(1, tui.plane().cell_y()));
    const pos = self.scroller.pos();
    const shift = @as(i64, pos.row) * ch + pos.yoffset - @as(i64, @intCast(self.display_top)) * ch;
    const max_shift: i64 = @as(i64, frame.top_rows) * ch;
    self.display_shift = @intCast(if (shift >= 0 and shift <= max_shift) shift else max_shift);
}

fn after_layer_submit(ctx: ?*anyopaque, handle: Layer.Handle) void {
    const self: *Self = @ptrCast(@alignCast(ctx orelse return));
    self.scroll_layer.submit(&self.plane, .{ .row = 0, .col = 0, .yoffset = self.display_shift }, .{ 0, 0 }, .{ .parent = handle, .top_px = self.gap_px, .top_clip_px = self.overdraw_px });
}

pub fn update(self: *Self) void {
    const vt = &self.vt.vt;
    const history = vt.historyRows();
    const view_rows = self.plane.dim_y();
    self.scroller.set_size(history + view_rows, view_rows);
    self.scroller.sync(history -| vt.scrollOffset());
    self.scroller.update();
    const yoffset: i64 = self.scroller.pos().yoffset;
    self.overdraw_px = switch (tui.config().terminal_overdraw_grid) {
        .always => self.gap_px,
        .scrollback => if (yoffset > 0 or vt.scrollOffset() > 0) self.gap_px else 0,
        .none => 0,
    };
    const gap: i64 = self.overdraw_px;
    self.vt.set_top_rows(@as(u8, @intFromBool(yoffset > 0 or gap > 0)) + @intFromBool(yoffset > 0 and yoffset < gap));
    const top = self.scroller.take_owner_top_ceil() orelse return;
    const current = history -| vt.scrollOffset();
    _ = self.vt.scroll(@intCast(@as(i64, @intCast(current)) - @as(i64, @intCast(top))));
}

pub fn walk(self: *Self, ctx: *anyopaque, f: Widget.WalkFn) bool {
    if (self.scroller.walk_overlay(ctx, f)) return true;
    return f(ctx, Widget.to(self), .visit);
}

fn apply_mouse_cursor(self: *Self) void {
    if (self.selection != null)
        tui.rdr().request_mouse_cursor(.text, self.hover)
    else
        tui.rdr().request_mouse_cursor(self.vt.pointer_shape, self.hover);
}

fn resolve_color(c: *vaxis.Cell.Color, palette: *const [256][3]u8) void {
    switch (c.*) {
        .index => |idx| c.* = .{ .rgb = palette[idx] },
        else => {},
    }
}

fn update_hover_pos(self: *Self, row: u16, col: u16) void {
    const pos: Position = .{ .row = row, .col = col };
    self.hover_pos = pos;
    if (self.last_hover_pos) |last| if (last.row == pos.row and last.col == pos.col)
        return;
    tui.need_render(@src());
}

fn reset_hover_pos(self: *Self) void {
    self.hover_pos = null;
    if (self.last_hover_pos) |_|
        tui.need_render(@src());
}

const RowIterator = struct {
    vt: *Vt.Terminal,
    row: usize,
    end: usize,
    window: ?Vt.Terminal.Window = null,
    window_first: usize = 0,

    const chunk_rows = 256;

    const Row = struct {
        screen: *const Vt.Screen,
        row: usize,
        number: usize,
    };

    fn deinit(self: *RowIterator) void {
        if (self.window) |*window| window.deinit();
        self.window = null;
    }

    fn next(self: *RowIterator) ?Row {
        if (self.row >= self.end) return null;
        if (self.window == null or self.row >= self.window_first + self.window.?.rows) {
            self.deinit();
            self.window = self.vt.window(self.row, @min(chunk_rows, self.end - self.row)) catch null;
            self.window_first = self.row;
        }
        const window = &(self.window orelse return null);
        if (window.rows == 0) return null;
        defer self.row += 1;
        return .{ .screen = &window.screen, .row = window.row + self.row - self.window_first, .number = self.row };
    }
};

fn rows(self: *Self, first: usize, end: usize) RowIterator {
    return .{ .vt = &self.vt.vt, .row = first, .end = end };
}

fn row_at(self: *Self, number: usize) RowIterator {
    return self.rows(number, number + 1);
}

fn probe_file_links(self: *Self, range: Vt.Terminal.CommandOutputRange) bool {
    var unknown: std.ArrayList([]const u8) = .empty;
    defer {
        for (unknown.items) |path| self.allocator.free(path);
        unknown.deinit(self.allocator);
    }
    var iter = self.rows(range.start, range.end);
    defer iter.deinit();
    while (iter.next()) |row| {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        row.screen.extractRowText(self.allocator, row.row, &line, null) catch continue;
        var pos: usize = 0;
        while (file_link.find_in_line(line.items[pos..])) |r| {
            const slice = line.items[pos + r.start .. pos + r.end];
            pos += r.end;
            const link = file_link.parse(slice) catch continue;
            const f = switch (link) {
                .file => |f| f,
                .dir, .url => continue,
            };
            if (tui.probed(f.path)) |_| continue;
            const path = self.allocator.dupe(u8, f.path) catch continue;
            unknown.append(self.allocator, path) catch self.allocator.free(path);
        }
    }
    if (unknown.items.len == 0) return false;
    tui.probe_all(unknown.items, .{ .bytes = tp.message.fmt(.{ "cmd", "terminal_open_file_links", .{"probed"} }).buf });
    return true;
}

/// Opens the link under a jump click once its file probe is done
fn open_pending_link_click(self: *Self, pos: Position) void {
    self.hover_pos = pos;
    self.last_hover_pos = null;
    const retry = self.update_file_link_highlight(true);
    if (self.file_link_) |*link| switch (link.*) {
        .file => |*fl| navigate_to_file_link(fl),
        .url => |url| tui.open_url(url.url),
        .dir => {},
    };
    if (self.file_link_ != null or !retry) self.link_click_pending = null;
}

/// Returns true if the link under the hover position is waiting for a file probe
fn update_file_link_highlight(self: *Self, force: bool) bool {
    var retry = false;
    defer self.last_hover_pos = if (retry) null else self.hover_pos;
    if (!(self.link_actions(self.hover_mods).hover or force)) {
        self.reset_file_link();
        return false;
    }
    const pos = self.hover_pos orelse {
        self.reset_file_link();
        return false;
    };

    if (self.last_hover_pos) |last| if (last.row == pos.row and last.col == pos.col)
        return false;

    if (self.file_link_highlight) |hl| {
        if (pos.row == hl.row and pos.col >= hl.start_col and pos.col < hl.end_col)
            return false;
        self.reset_file_link();
    }

    if (pos.row >= self.vt.vt.back_screen.height) return false;
    var row_iter = self.row_at(self.display_top + pos.row);
    defer row_iter.deinit();
    const row = row_iter.next() orelse return false;
    const screen = row.screen;
    const screen_row = row.row;

    if (self.try_set_osc8_highlight(screen, screen_row, pos, &retry)) return false;

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(self.allocator);
    var col_at_byte: std.ArrayList(u16) = .empty;
    defer col_at_byte.deinit(self.allocator);
    screen.extractRowText(self.allocator, screen_row, &row_text, &col_at_byte) catch return retry;
    if (row_text.items.len == 0) return retry;

    const byte_offset = byte_offset_for_col(col_at_byte.items, pos.col) orelse return retry;
    const range = file_link.find_at_point(row_text.items, byte_offset) orelse return retry;
    var link = file_link.parse(row_text.items[range.start..range.end]) catch return retry;
    switch (link) {
        .file => |*f| switch (tui.probe_link(f.path)) {
            .text_file => f.exists = true,
            .unknown => {
                retry = true;
                return retry;
            },
            .other => return retry,
        },
        .url => {},
        .dir => return retry,
    }
    const start_col = col_at_byte.items[range.start];
    const end_col = col_at_byte.items[range.end];
    if (end_col <= start_col) return retry;
    self.set_file_link(link, .{ .row = pos.row, .start_col = start_col, .end_col = end_col }) catch @panic("OOM terminal_view.set_file_link");
    return false;
}

fn try_set_osc8_highlight(self: *Self, screen: *const Vt.Screen, screen_row: usize, pos: Position, retry: *bool) bool {
    if (screen.width == 0) return false;
    const total_rows = screen.buf.len / screen.width;
    if (screen_row >= total_rows) return false;
    if (pos.col >= screen.width) return false;
    const row_base = screen_row * screen.width;
    const center = &screen.buf[row_base + pos.col];
    if (center.uri.items.len == 0) return false;
    const uri = center.uri.items;
    const uri_id = center.uri_id.items;

    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(self.allocator);
    var link = file_link.url_parse(uri, &path_buf, self.allocator) catch return false;
    switch (link) {
        .file => |*f| switch (tui.probe_link(f.path)) {
            .text_file => f.exists = true,
            .unknown => {
                retry.* = true;
                return false;
            },
            .other => return false,
        },
        .url => {},
        .dir => return false,
    }

    var start_col: u16 = pos.col;
    while (start_col > 0) : (start_col -= 1) {
        const cell = &screen.buf[row_base + start_col - 1];
        if (!std.mem.eql(u8, cell.uri.items, uri)) break;
        if (!std.mem.eql(u8, cell.uri_id.items, uri_id)) break;
    }
    var end_col: u16 = pos.col + 1;
    while (end_col < screen.width) : (end_col += 1) {
        const cell = &screen.buf[row_base + end_col];
        if (!std.mem.eql(u8, cell.uri.items, uri)) break;
        if (!std.mem.eql(u8, cell.uri_id.items, uri_id)) break;
    }

    self.set_file_link(link, .{ .row = pos.row, .start_col = start_col, .end_col = end_col }) catch @panic("OOM terminal_view.set_file_link");
    return true;
}

fn render_file_link_highlight(self: *Self, theme: *const Widget.Theme) void {
    const hl = self.file_link_highlight orelse return;
    var col: u16 = hl.start_col;
    while (col < hl.end_col) : (col += 1) {
        self.plane.cursor_move_yx(@intCast(hl.row), @intCast(col));
        self.render_file_link_highlight_cell(theme.editor_cursor_secondary);
    }
}

inline fn render_file_link_highlight_cell(self: *Self, style: Widget.Theme.Style) void {
    var cell = self.plane.cell_init();
    _ = self.plane.at_cursor_cell(&cell) catch return;
    cell.cell.style.ul_style = .curly;
    if (style.bg) |ul_col| cell.set_under_color(ul_col.color);
    _ = self.plane.putc(&cell) catch {};
}

fn render_selection(self: *Self, theme: *const Widget.Theme) void {
    self.reconcile_selection();
    const sel = self.selection orelse return;
    const s = sel.ordered();
    const screen = self.vt.vt.back_screen;
    if (screen.height == 0 or screen.width == 0) return;
    const top = self.display_top;
    var abs = s.start.row;
    while (abs <= s.end.row) : (abs += 1) {
        if (abs < top) continue;
        const vrow = abs - top;
        if (vrow >= self.plane.dim_y()) break;
        const col_start: u16 = if (abs == s.start.row) s.start.col else 0;
        const col_end: u16 = if (abs == s.end.row) s.end.col else screen.width - 1;
        var col: u16 = col_start;
        while (col <= col_end and col < screen.width) : (col += 1) {
            self.plane.cursor_move_yx(@intCast(vrow), @intCast(col));
            self.render_selection_cell(theme);
        }
    }
}

inline fn render_selection_cell(self: *Self, theme: *const Widget.Theme) void {
    var cell = self.plane.cell_init();
    _ = self.plane.at_cursor_cell(&cell) catch return;
    cell.set_style_bg(theme.terminal_selection);
    cell.set_style_fg(theme.terminal_selection);
    _ = self.plane.putc(&cell) catch {};
}

const LinkActions = struct { jump: bool, hover: bool };

fn link_actions(self: *const Self, mods: MouseEvent.Modifiers) LinkActions {
    if (self.vt.vt.isAltScreen()) {
        const armed = mods.ctrl and mods.shift;
        return .{ .jump = armed, .hover = armed };
    }
    const actions = tui.mouse_actions(mods);
    return .{ .jump = actions.jump, .hover = actions.hover };
}

fn want_selection(self: *Self, mods: MouseEvent.Modifiers) bool {
    return mods.shift or
        (self.vt.vt.back_screen == &self.vt.vt.back_screen_pri and
            self.vt.vt.mode.mouse == .none);
}

fn vt_mouse_event(self: *Self, coord: MouseEvent.Coord, button: vaxis.Mouse.Button, mods: MouseEvent.Modifiers, @"type": vaxis.Mouse.Type) vaxis.Mouse {
    const screen = self.vt.vt.back_screen;
    var geom = self.plane.mouse_geometry();
    geom.origin_y += self.gap_px;
    const cell = coord.to_cell(geom);
    const row = std.math.clamp(cell.row, 0, @as(i32, screen.height) - 1);
    const col = std.math.clamp(cell.col, 0, @as(i32, screen.width) - 1);
    return .{
        .col = @intCast(col),
        .row = @intCast(row),
        .xoffset = if (col == cell.col) cell.xoffset else 0,
        .yoffset = if (row == cell.row) cell.yoffset else 0,
        .button = button,
        .mods = mods.to_vaxis(),
        .type = @"type",
    };
}

fn coord_to_position(self: *Self, coord: MouseEvent.Coord) Position {
    const screen = self.vt.vt.back_screen;
    const cell = coord.to_cell(self.scroll_layer.geometry(&self.plane));
    const vrow: usize = if (cell.row < 0) 0 else @min(@as(usize, @intCast(cell.row)), screen.height);
    const vcol: usize = if (cell.col < 0) 0 else @min(@as(usize, @intCast(cell.col)), @as(usize, screen.width) -| 1);
    return .{ .row = self.display_top + vrow, .col = @intCast(vcol) };
}

fn prompt_click(self: *Self, coord: MouseEvent.Coord) void {
    if (!tui.config().terminal_prompt_click_to_move) return;
    const vt = &self.vt.vt;
    if (vt.mode.mouse != .none or vt.scrollOffset() != 0) return;
    const screen = vt.back_screen;
    const cell = coord.to_cell(self.plane.mouse_geometry());
    if (cell.row < 0 or cell.col < 0) return;
    const row: u16 = @intCast(@min(@as(usize, @intCast(cell.row)), screen.height -| 1));
    const col: u16 = @intCast(@min(@as(usize, @intCast(cell.col)), @as(usize, screen.width) -| 1));
    _ = vt.promptClick(col, row, tui.config().terminal_prompt_click_implicit_line);
}

fn selection_start(self: *Self, coord: MouseEvent.Coord) void {
    const pos = self.coord_to_position(coord);
    self.begin_selection(.char, pos, .{ .begin = pos, .end = pos });
}

fn begin_selection(self: *Self, mode: SelectionMode, anchor: Position, span: Selection) void {
    self.selection_mode = mode;
    self.selection_anchor = anchor;
    self.selection = span;
    self.selecting = true;
    self.selection_dropped = self.vt.vt.droppedRows();
    self.selection_gen = self.watch_selection();
    tui.need_render(@src());
}

fn watch_selection(self: *Self) usize {
    const range: ?Vt.Terminal.RowRange = if (self.selection) |sel| blk: {
        const s = sel.ordered();
        break :blk .{ .first = s.start.row + self.selection_dropped, .last = s.end.row + self.selection_dropped };
    } else null;
    const state = self.vt.vt.watchSelection(range);
    self.selection_shift = state.shift;
    return state.gen;
}

fn next_click(self: *Self, coord: MouseEvent.Coord) u8 {
    const now = root.get_now().toMilliseconds();
    const pos = self.coord_to_position(coord);
    const same = self.last_click_pos.row == pos.row and self.last_click_pos.col == pos.col;
    if (same and self.click_count > 0 and self.click_count < 3 and now - self.last_click_ms <= double_click_time_ms)
        self.click_count += 1
    else
        self.click_count = 1;
    self.last_click_ms = now;
    self.last_click_pos = pos;
    return self.click_count;
}

fn col_class(row: RowIterator.Row, col: u16) CharClass {
    const bytes = row.screen.buf[row.row * row.screen.width + col].char.bytes();
    if (bytes.len == 0) return .space;
    const c = bytes[0];
    if (c == ' ' or c == '\t') return .space;
    if (c >= 0x80 or std.ascii.isAlphanumeric(c) or c == '_') return .word;
    return .other;
}

fn word_range(self: *Self, pos: Position) Selection {
    var c0 = pos.col;
    var c1 = pos.col;
    var row_iter = self.row_at(pos.row);
    defer row_iter.deinit();
    const row = row_iter.next() orelse return .{ .begin = pos, .end = pos };
    const cls = col_class(row, pos.col);
    if (cls != .space) {
        while (c0 > 0 and col_class(row, c0 - 1) == cls) c0 -= 1;
        while (c1 + 1 < row.screen.width and col_class(row, c1 + 1) == cls) c1 += 1;
    }
    return .{ .begin = .{ .row = pos.row, .col = c0 }, .end = .{ .row = pos.row, .col = c1 } };
}

fn line_range(self: *Self, pos: Position) Selection {
    const screen = self.vt.vt.back_screen;
    return .{ .begin = .{ .row = pos.row, .col = 0 }, .end = .{ .row = pos.row, .col = screen.width -| 1 } };
}

fn select_word(self: *Self, coord: MouseEvent.Coord) void {
    const screen = self.vt.vt.back_screen;
    if (screen.width == 0) return;
    const pos = self.coord_to_position(coord);
    self.begin_selection(.word, pos, self.word_range(pos));
}

fn select_line(self: *Self, coord: MouseEvent.Coord) void {
    const screen = self.vt.vt.back_screen;
    if (screen.width == 0) return;
    const pos = self.coord_to_position(coord);
    self.begin_selection(.line, pos, self.line_range(pos));
}

fn pos_le(a: Position, b: Position) bool {
    return a.row < b.row or (a.row == b.row and a.col <= b.col);
}

fn union_range(a: Selection, b: Selection) Selection {
    return .{
        .begin = if (pos_le(a.begin, b.begin)) a.begin else b.begin,
        .end = if (pos_le(a.end, b.end)) b.end else a.end,
    };
}

fn reconcile_selection(self: *Self) void {
    var sel = self.selection orelse return;
    if (self.vt.vt.selectionGen() != self.selection_gen) return self.clear_selection();

    const shift = self.vt.vt.selectionShift();
    const dropped = self.vt.vt.droppedRows();
    const delta = (shift - self.selection_shift) - @as(isize, @intCast(dropped -| self.selection_dropped));
    self.selection_shift = shift;
    self.selection_dropped = @max(dropped, self.selection_dropped);
    if (delta == 0) return;
    sel.begin.row = move_row(sel.begin.row, delta) orelse return self.clear_selection();
    sel.end.row = move_row(sel.end.row, delta) orelse return self.clear_selection();
    self.selection_anchor.row = move_row(self.selection_anchor.row, delta) orelse 0;
    self.selection = sel;
}

fn move_row(row: usize, delta: isize) ?usize {
    const moved = @as(isize, @intCast(row)) + delta;
    return if (moved < 0) null else @intCast(moved);
}

fn selection_extend(self: *Self, coord: MouseEvent.Coord) void {
    self.reconcile_selection();
    if (self.selection == null) return;
    const cur = self.coord_to_position(coord);
    self.selection = switch (self.selection_mode) {
        .char => .{ .begin = self.selection.?.begin, .end = cur },
        .word => union_range(self.word_range(self.selection_anchor), self.word_range(cur)),
        .line => union_range(self.line_range(self.selection_anchor), self.line_range(cur)),
    };
    _ = self.watch_selection();
    tui.need_render(@src());
}

fn beyond_drag_tolerance(self: *Self, from: MouseEvent.Coord, to: MouseEvent.Coord) bool {
    const geom = self.plane.mouse_geometry();
    const a = from.to_cell(geom);
    const b = to.to_cell(geom);
    return @abs(a.col - b.col) > 1 or @abs(a.row - b.row) > 1;
}

fn selection_finish(self: *Self) void {
    self.selecting = false;
    if (self.selection_mode == .char) if (self.selection) |sel| {
        if (sel.begin.row == sel.end.row and sel.begin.col == sel.end.col) {
            self.selection = null;
            _ = self.watch_selection();
            tui.need_render(@src());
        }
    };
    if (self.selection != null) self.copy_selection_to_primary();
}

fn copy_selection_to_primary(self: *Self) void {
    const text = (self.selection_text(self.allocator) catch return) orelse return;
    defer self.allocator.free(text);
    if (text.len == 0) return;
    tui.primary_send_to_system(text);
}

fn paste_from_primary(_: *Self) void {
    tui.request_paste(.primary_selection, .focus);
}

fn clear_selection(self: *Self) void {
    self.right_press = null;
    if (self.selection != null or self.selecting) {
        self.selection = null;
        self.selecting = false;
        _ = self.watch_selection();
        tui.need_render(@src());
    }
}

fn selection_text(self: *Self, out_allocator: Allocator) !?[]u8 {
    self.reconcile_selection();
    const sel = self.selection orelse return null;
    const s = sel.ordered();
    var out: std.Io.Writer.Allocating = .init(out_allocator);
    errdefer out.deinit();

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(self.allocator);
    var col_at_byte: std.ArrayList(u16) = .empty;
    defer col_at_byte.deinit(self.allocator);

    var need_newline = false;
    var iter = self.rows(s.start.row, s.end.row + 1);
    defer iter.deinit();
    while (iter.next()) |r| {
        const screen = r.screen;
        const row = r.row;
        line.clearRetainingCapacity();
        col_at_byte.clearRetainingCapacity();
        try screen.extractRowText(self.allocator, row, &line, &col_at_byte);

        const c0: u16 = if (r.number == s.start.row) s.start.col else 0;
        const c1: u16 = if (r.number == s.end.row) s.end.col else screen.width - 1;
        const start_byte = col_start_byte(col_at_byte.items, c0);
        const end_byte = col_start_byte(col_at_byte.items, c1 +| 1);
        const seg = line.items[start_byte..end_byte];

        const wrapped = screen.rowWrapped(row);
        if (need_newline) try out.writer.writeByte('\n');
        try out.writer.writeAll(if (wrapped) seg else std.mem.trimEnd(u8, seg, " \t"));
        need_newline = !wrapped;
    }
    if (self.selection_mode == .line) try out.writer.writeByte('\n');
    return try out.toOwnedSlice();
}

fn col_start_byte(col_at_byte: []const u16, col: u16) usize {
    for (col_at_byte, 0..) |c, i| if (c >= col) return i;
    return col_at_byte.len -| 1;
}

fn byte_offset_for_col(col_at_byte: []const u16, col: u16) ?usize {
    if (col_at_byte.len == 0) return null;
    // The final entry maps "one past the last byte" to its column. If the
    // hovered column is at or beyond that, the hover is past end-of-line.
    if (col >= col_at_byte[col_at_byte.len - 1]) return null;
    var i: usize = 0;
    while (i < col_at_byte.len - 1) : (i += 1) {
        if (col_at_byte[i] <= col and col < col_at_byte[i + 1]) return i;
    }
    return null;
}

pub fn handle_resize(self: *Self, pos: Widget.Box) void {
    self.right_press = null;
    self.gap_px = pos.extra_y;
    self.scroller.overlay_top_px = pos.extra_y;
    self.scroller.overlay_right_px = pos.extra_x;
    self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
    self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
    self.scroller.resize_overlay(pos);
    var view = pos;
    view.frame = .{};
    self.scroller.set_view(view, &self.plane);
    self.vt.resize(pos);
}

fn navigate_to_file_link(dest: *const file_link.FileDest) void {
    tp.self_pid().send(.{ "cmd", "navigate", .{
        .file = dest.path,
        .goto = .{ dest.line orelse 1, dest.column orelse 1, "byte" },
    } }) catch |e| {
        std.log.err("send navigate failed: {t}", .{e});
        return;
    };
}

fn paste(self: *Self, text: []const u8) void {
    if (tui.config().terminal_selection_clear_on_typing) self.clear_selection();
    self.vt.paste(text);
    tui.need_render(@src());
}

pub fn send_text(self: *Self, text: []const u8) void {
    self.paste(text);
    if (tui.config().terminal_newline_after_send) {
        // non-bracketed newline to trigger repl execute
        const pty_writer = self.vt.vt.get_pty_writer();
        pty_writer.writeAll("\r") catch {};
        pty_writer.flush() catch {};
    }
    tui.need_render(@src());
}

fn scroll_command_to_top(self: *Self, target_row: usize) void {
    const offset = self.vt.vt.liveHistoryRows() -| target_row;
    self.scroller.glide_to(self.vt.vt.historyRows() -| offset);
}

const Commands = command.Collection(cmds);

const cmds = struct {
    pub const Target = Self;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn terminal_toggle_passthrough(self: *Self, _: Ctx) Result {
        try self.set_input_mode(switch (self.input_mode) {
            .terminal => .passthrough,
            .passthrough => .terminal,
        });
    }
    pub const terminal_toggle_passthrough_meta: Meta = .{ .description = "Terminal: Toggle passthrough mode" };

    pub fn terminal_kill(self: *Self, _: Ctx) Result {
        self.vt.kill();
    }
    pub const terminal_kill_meta: Meta = .{ .description = "Terminal: Kill running application (SIGTERM)" };

    pub fn terminal_send_input(self: *Self, ctx: Ctx) Result {
        var text: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&text)}))
            return error.InvalidTerminalSendInputArgument;
        _ = self.vt.scroll_to_bottom();
        const pty_writer = self.vt.vt.get_pty_writer();
        pty_writer.writeAll(text) catch {};
        pty_writer.flush() catch {};
        self.vt.block_render_for_output();
        tui.need_render(@src());
    }
    pub const terminal_send_input_meta: Meta = .{ .arguments = &.{.string} };

    pub fn terminal_copy_selection(self: *Self, _: Ctx) Result {
        const clipboard = tui.clipboard();
        const text = (try self.selection_text(clipboard.allocator)) orelse return;
        if (text.len == 0) {
            clipboard.allocator.free(text);
            return;
        }
        clipboard.clear_all();
        clipboard.start_group();
        clipboard.add_chunk(text);
        tui.clipboard_send_to_system() catch {};
    }
    pub const terminal_copy_selection_meta: Meta = .{ .description = "Terminal: Copy" };

    pub fn terminal_scroll_up(self: *Self, _: Ctx) Result {
        self.scroller.scroll(.half_page_up);
    }
    pub const terminal_scroll_up_meta: Meta = .{ .description = "Terminal: Scroll up" };

    pub fn terminal_scroll_down(self: *Self, _: Ctx) Result {
        self.scroller.scroll(.half_page_down);
    }
    pub const terminal_scroll_down_meta: Meta = .{ .description = "Terminal: Scroll down" };

    pub fn terminal_scroll_previous_command(self: *Self, _: Ctx) Result {
        const marks = try self.vt.vt.commandMarks(self.allocator);
        defer self.allocator.free(marks);
        const target = Vt.Terminal.prevCommandRow(marks, self.vt.vt.viewTop()) orelse return;
        self.scroll_command_to_top(target);
    }
    pub const terminal_scroll_previous_command_meta: Meta = .{ .description = "Terminal: Scroll to previous command" };

    pub fn terminal_scroll_next_command(self: *Self, _: Ctx) Result {
        const screen = &self.vt.vt.back_screen_pri;
        const marks = try self.vt.vt.commandMarks(self.allocator);
        defer self.allocator.free(marks);
        if (Vt.Terminal.nextCommandRow(marks, self.vt.vt.viewTop())) |target| {
            self.scroll_command_to_top(target);
        } else if (self.vt.vt.historyRows() < screen.height) {
            // Less than a screenful of scrollback: keep the last command
            // pinned at the top rather than jumping past it.
            if (Vt.Terminal.lastCommandRow(marks)) |target|
                self.scroll_command_to_top(target);
        } else if (self.vt.vt.scrollOffset() != 0) {
            // Past the last command: return to the active terminal position.
            self.scroller.glide_to(self.scroller.max_top());
        }
    }
    pub const terminal_scroll_next_command_meta: Meta = .{ .description = "Terminal: Scroll to next command" };

    pub fn terminal_open_file_links(self: *Self, ctx: Ctx) Result {
        const probed = ctx.args.match(.{"probed"}) catch false;
        const marks = try self.vt.vt.commandMarks(self.allocator);
        defer self.allocator.free(marks);
        const end_row = self.vt.vt.liveHistoryRows() + self.vt.vt.back_screen_pri.height;
        // When scrolled up, grab the command whose output is currently shown
        const range = (if (self.vt.vt.scrollOffset() == 0)
            Vt.Terminal.lastCommandOutputRange(marks, end_row)
        else
            Vt.Terminal.commandOutputRangeAt(marks, self.vt.vt.viewTop(), end_row)) orelse {
            std.log.info("terminal: no command output available", .{});
            return;
        };
        if (!probed and self.probe_file_links(range)) return;

        // dedupe to avoid multiple entries for the same file position
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            seen.deinit(self.allocator);
        }

        var sent: usize = 0;
        const mv = tui.mainview() orelse return;
        var title_buf: [256]u8 = undefined;
        const title = self.vt.get_title();
        const stream = mv.open_filelist_stream(.terminal_links, .{
            .title = if (title.len > 0)
                std.fmt.bufPrint(&title_buf, "Links: {s}", .{title}) catch "Links"
            else
                "Links",
            .close_if_empty = true,
        }) catch return;
        var iter = self.rows(range.start, range.end);
        defer iter.deinit();
        while (iter.next()) |row| {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(self.allocator);
            row.screen.extractRowText(self.allocator, row.row, &line, null) catch continue;
            var pos: usize = 0;
            while (file_link.find_in_line(line.items[pos..])) |r| {
                const slice = line.items[pos + r.start .. pos + r.end];
                pos += r.end;
                const link = file_link.parse(slice) catch continue;
                const f = switch (link) {
                    .file => |f| f,
                    .dir, .url => continue,
                };
                const info = tui.probed(f.path) orelse continue;
                if (!info.is_text_file()) continue;
                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = project_manager.normalize_file_path(f.path, &path_buf);
                const key = std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ path, f.line orelse 0 }) catch continue;
                const gop = seen.getOrPut(self.allocator, key) catch {
                    self.allocator.free(key);
                    continue;
                };
                if (gop.found_existing) {
                    self.allocator.free(key);
                    continue;
                }
                const l = f.line orelse 0;
                const c = (f.column orelse 1) -| 1;
                const end_l = f.end_line orelse l;
                const end_c = if (f.end_column) |end_column| end_column -| 1 else c;
                tp.self_pid().send(.{ "FLS", stream, path, l, c, end_l, end_c, line.items }) catch {};
                sent += 1;
            }
        }
        tp.self_pid().send(.{ "FLS", stream, "done" }) catch {};
        std.log.info("terminal: {d} file link{s} found", .{ sent, if (sent != 1) "s" else "" });
    }
    pub const terminal_open_file_links_meta: Meta = .{ .description = "Terminal: Open file links" };

    pub fn terminal_open_scrollback_buffer(self: *Self, _: Ctx) Result {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        try self.vt.extract_text(self.allocator, &content);
        try content.append(self.allocator, '\n');

        var buffer_name: std.ArrayList(u8) = .empty;
        defer buffer_name.deinit(self.allocator);
        try buffer_name.append(self.allocator, '*');
        if (self.vt.title.items.len > 0) {
            try buffer_name.appendSlice(self.allocator, self.vt.title.items);
        } else {
            var w: std.Io.Writer.Allocating = .init(self.allocator);
            defer w.deinit();
            self.vt.get_running_cmd(&w.writer) catch {};
            if (w.written().len > 0)
                try buffer_name.appendSlice(self.allocator, w.written())
            else
                try buffer_name.appendSlice(self.allocator, "scrollback");
        }
        try buffer_name.append(self.allocator, '*');

        if (tui.get_buffer_manager()) |bm|
            if (bm.get_buffer_for_file(buffer_name.items)) |buf|
                bm.delete_buffer(buf);

        try command.executeName("create_scratch_buffer", command.fmt(.{
            buffer_name.items, content.items, "text",
        }));

        if (tui.mainview()) |mv| if (mv.is_panel_maximized())
            try command.executeName("toggle_maximize_panel", .empty());
        self.unfocus();
    }
    pub const terminal_open_scrollback_buffer_meta: Meta = .{ .description = "Terminal: Open scrollback buffer" };

    pub fn terminal_open_last_command_output(self: *Self, _: Ctx) Result {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(self.allocator);
        _ = try self.vt.extract_last_command_output(self.allocator, &content) orelse return;
        try content.append(self.allocator, '\n');

        var buffer_name: std.ArrayList(u8) = .empty;
        defer buffer_name.deinit(self.allocator);
        try buffer_name.appendSlice(self.allocator, "*output*");

        if (tui.get_buffer_manager()) |bm|
            if (bm.get_buffer_for_file(buffer_name.items)) |buf|
                bm.delete_buffer(buf);

        try command.executeName("create_scratch_buffer", command.fmt(.{
            buffer_name.items, content.items, "text",
        }));

        if (tui.mainview()) |mv| if (mv.is_panel_maximized())
            try command.executeName("toggle_maximize_panel", .empty());
        self.unfocus();
    }
    pub const terminal_open_last_command_output_meta: Meta = .{ .description = "Terminal: Open last command output" };
};
