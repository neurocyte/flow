const std = @import("std");
const keybind = @import("keybind");
const command = @import("command");
const Plane = @import("renderer").Plane;
const KeyhintsDetails = @import("config").KeyhintsDetails;

const tui = @import("tui.zig");
const SessionContext = @import("SessionContext");
const Widget = @import("Widget.zig");

const widget_type: Widget.Type = .hint_window;
const min_rows_above_panel = 5;

const State = struct {
    show_page: usize = 0,
    home_box: ?Widget.Box = null,
    dodging: bool = false,
};

pub const Filter = enum { prefix, mode, all, global };

pub fn render_input_mode(input_mode: ?*const keybind.Mode, allocator: std.mem.Allocator, filter: Filter, details: KeyhintsDetails, enable_prefix_keyhints: bool, select_mode: keybind.SelectMode, theme: *const Widget.Theme) void {
    const mode = input_mode orelse return;
    var title_buf: [256]u8 = undefined;
    var title: std.Io.Writer = .fixed(&title_buf);
    title.print("{s}/{s}", .{ keybind.get_namespace(), mode.bindings.config_section }) catch {};
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    if (enable_prefix_keyhints) {
        const key_events = mode.current_key_event_sequence_bindings(allocator, select_mode) catch return;
        defer allocator.free(key_events);
        if (key_events.len > 0) {
            var prefix_buf: [256]u8 = undefined;
            var prefix: std.Io.Writer = .fixed(&prefix_buf);
            prefix.print("{f}", .{keybind.current_key_event_sequence_fmt()}) catch {};
            const rows = build_rows(arena.allocator(), key_events, prefix.buffered().len, .hidden) catch return;
            return render(title.buffered(), prefix.buffered(), rows, theme);
        }
    }
    const bindings = (bindings_for(mode, allocator, filter, select_mode) catch return) orelse return hide();
    defer allocator.free(bindings);
    const rows = build_rows(arena.allocator(), bindings, 0, switch (details) {
        .auto => if (filter == .all) .shown else .hidden,
        .shown => .shown,
        .hidden => .hidden,
    }) catch return;
    return render(switch (filter) {
        .mode => mode_title(&title_buf, mode.bindings.config_section),
        .global => "global",
        else => title.buffered(),
    }, "", rows, theme);
}

fn bindings_for(mode: *const keybind.Mode, allocator: std.mem.Allocator, filter: Filter, select_mode: keybind.SelectMode) error{OutOfMemory}!?[]const keybind.Binding {
    return switch (filter) {
        .prefix => null,
        .mode => try mode.current_mode_bindings(allocator, select_mode),
        .all => try mode.current_bindings(allocator, select_mode),
        .global => try keybind.current_global_bindings(allocator, select_mode),
    };
}

pub fn write(allocator: std.mem.Allocator, writer: *std.Io.Writer, mode: *const keybind.Mode, filter: Filter) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const bindings = try bindings_for(mode, allocator, filter, .all) orelse return error.InvalidKeybindFilter;
    defer allocator.free(bindings);
    const rows = try build_rows(arena.allocator(), bindings, 0, .shown);
    if (filter == .global)
        try writer.writeAll("global\n\n")
    else
        try writer.print("{s}/{s}\n\n", .{ keybind.get_namespace(), mode.bindings.config_section });
    var keys_width: usize = 0;
    var description_width: usize = 0;
    var command_width: usize = 0;
    for (rows) |row| {
        keys_width = @max(keys_width, tui.egc_chunk_width(row.text, 0, 1));
        description_width = @max(description_width, tui.egc_chunk_width(row.description, 0, 1));
        command_width = @max(command_width, tui.egc_chunk_width(row.command, 0, 1));
    }
    for (rows) |row| {
        try writer.splatByteAll(' ', keys_width - tui.egc_chunk_width(row.text, 0, 1));
        try writer.print("{s}  {s}", .{ row.text, row.description });
        try writer.splatByteAll(' ', description_width - tui.egc_chunk_width(row.description, 0, 1) + 2);
        try writer.writeAll(row.command);
        try writer.splatByteAll(' ', command_width - tui.egc_chunk_width(row.command, 0, 1) + 2);
        try writer.print("{s}\n", .{row.sources});
    }
}

const Row = struct {
    keys: std.ArrayList([]const u8) = .empty,
    text: []const u8 = "",
    description: []const u8,
    first_command: []const u8 = "",
    more_commands: bool = false,
    command: []const u8 = "",
    source_modes: std.ArrayList([]const u8) = .empty,
    sources: []const u8 = "",
};

const Details = enum { hidden, shown };

/// one row per description, with the keys of all bindings that share it
fn build_rows(allocator: std.mem.Allocator, bindings: []const keybind.Binding, prefix_len: usize, details: Details) error{ OutOfMemory, WriteFailed }![]Row {
    var rows: std.ArrayList(Row) = .empty;
    for (bindings) |*binding| {
        const description = get_description(binding);
        const row = for (rows.items) |*row| {
            if (std.mem.eql(u8, row.description, description)) break row;
        } else blk: {
            const row = try rows.addOne(allocator);
            row.* = .{ .description = description };
            break :blk row;
        };
        const text = try std.fmt.allocPrint(allocator, "{f}", .{keybind.key_event_sequence_fmt(binding.key_events)});
        try row.keys.append(allocator, std.mem.trimStart(u8, text[@min(prefix_len, text.len)..], " "));
        if (details == .shown) {
            const first = binding.commands[0].command;
            // args is a cbor array, an empty one is a single byte
            if (binding.commands.len > 1 or binding.commands[0].args.len > 1) row.more_commands = true;
            if (row.first_command.len == 0)
                row.first_command = first
            else if (!std.mem.eql(u8, row.first_command, first))
                row.more_commands = true;
            const source_mode = if (binding.source_info.mode.len > 0) binding.source_info.mode else "global";
            if (keybind.index_of_string(row.source_modes.items, source_mode) == null)
                try row.source_modes.append(allocator, source_mode);
        }
    }
    for (rows.items) |*row| {
        row.text = try keybind.format_hint_keys(allocator, &row.keys);
        row.command = if (row.more_commands) try std.fmt.allocPrint(allocator, "{s}, …", .{row.first_command}) else row.first_command;
        row.sources = try std.mem.join(allocator, ", ", row.source_modes.items);
    }
    return rows.items;
}

fn get_description(binding: *const keybind.Binding) []const u8 {
    if (binding.description.len > 0) return binding.description;
    const id = binding.commands[0].command_id orelse
        command.get_id(binding.commands[0].command) orelse
        return binding.commands[0].command;
    const description = command.get_description(id) orelse return "[n/a]";
    return if (description.len > 0) description else binding.commands[0].command;
}

fn mode_title(buf: []u8, config_section: []const u8) []const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, config_section, '/')) |pos| config_section[pos + 1 ..] else config_section;
    const len = @min(name.len, buf.len);
    @memcpy(buf[0..len], name[0..len]);
    std.mem.replaceScalar(u8, buf[0..len], '_', ' ');
    return buf[0..len];
}

pub fn scroll() void {
    SessionContext.get(State).show_page += 1;
}

pub fn reset_scroll() void {
    SessionContext.get(State).show_page = 0;
}

pub fn hide() void {
    SessionContext.get(State).home_box = null;
}

pub fn mouse_moved() void {
    const box = SessionContext.get(State).home_box orelse return;
    if (SessionContext.get(State).dodging != is_mouse_over(box)) tui.need_render(@src());
}

fn is_mouse_over(box: Widget.Box) bool {
    const cell = tui.mouse_cell() orelse return false;
    if (cell.row < 0 or cell.col < 0) return false;
    return box.is_abs_coord_inside(@intCast(cell.row), @intCast(cell.col));
}

fn render(title: []const u8, key_events: []const u8, rows: []const Row, theme: *const Widget.Theme) void {
    SessionContext.get(State).home_box = null;
    // return if something is already rendering to the top layer
    if (tui.have_top_layer()) return;
    if (rows.len == 0) return;

    var max_prefix_len: usize = 0;
    var max_description_len: usize = 0;
    var max_command_len: usize = 0;
    var max_sources_len: usize = 0;
    for (rows) |row| {
        max_prefix_len = @max(max_prefix_len, tui.egc_chunk_width(row.text, 0, 1));
        max_description_len = @max(max_description_len, tui.egc_chunk_width(row.description, 0, 1));
        max_command_len = @max(max_command_len, tui.egc_chunk_width(row.command, 0, 1));
        max_sources_len = @max(max_sources_len, tui.egc_chunk_width(row.sources, 0, 1));
    }
    const command_len = if (max_command_len > 0) max_command_len + 2 else 0;
    const sources_len = if (max_sources_len > 0) max_sources_len + 2 else 0;
    const max_len = max_prefix_len + max_description_len + command_len + sources_len + 2 + 2;
    const widget_style = tui.get_widget_style(widget_type);
    const scr = tui.screen();
    const padding_h = widget_style.padding.top + widget_style.padding.bottom;
    const bottom: usize, const max_screen_height: usize = blk: {
        const full: struct { usize, usize } = .{ scr.h -| 1, scr.h -| padding_h -| 3 };
        const panel_y = (tui.mainview() orelse break :blk full).panel_top_row() orelse break :blk full;
        const above = panel_y -| padding_h -| 2;
        if (above < @min(rows.len, min_rows_above_panel)) break :blk full;
        break :blk .{ panel_y, above };
    };
    const max_items = @min(rows.len, max_screen_height);
    const page_size = max_screen_height;
    var top = SessionContext.get(State).show_page * page_size;
    if (top >= rows.len) {
        top = 0;
        SessionContext.get(State).show_page = 0;
    }
    var box: Widget.Box = .{
        .h = max_items,
        .w = max_len + widget_style.padding.left -| widget_style.padding.right,
        .x = scr.w -| max_len -| 2 -| widget_style.padding.left -| widget_style.padding.right,
        .y = bottom -| max_items -| padding_h,
    };
    var deco_box = box.from_client_box(widget_style.padding);
    SessionContext.get(State).home_box = deco_box;
    SessionContext.get(State).dodging = is_mouse_over(deco_box);
    if (SessionContext.get(State).dodging) deco_box.x = scr.w -| (deco_box.x + deco_box.w);

    var top_layer_ = tui.top_layer(deco_box, 0, 0, .overlay) orelse return;
    widget_style.render_decoration(deco_box, widget_type, &top_layer_, theme);

    if (rows.len > max_items) {
        if (widget_style.padding.bottom > 0) {
            top_layer_.cursor_move_yx(@intCast(top_layer_.window.height -| 1), @intCast(max_len -| 13));
            _ = top_layer_.print("{s} {d}/{d} {s}", .{
                widget_style.border.sib,
                top,
                rows.len,
                widget_style.border.sie,
            }) catch {};
            const namespace = keybind.current_namespace();
            if (deco_box.w > 60) {
                top_layer_.cursor_move_yx(@intCast(top_layer_.window.height -| 1), @intCast(4));
                _ = top_layer_.print("{s} {s} more, {s} toggle, {s} details {s}", .{
                    widget_style.border.sib,
                    namespace.scroll_hints_key,
                    namespace.toggle_hints_key,
                    namespace.toggle_details_hints_key,
                    widget_style.border.sie,
                }) catch {};
            } else if (deco_box.w > 30) {
                top_layer_.cursor_move_yx(@intCast(top_layer_.window.height -| 1), @intCast(4));
                _ = top_layer_.print("{s} {s} more, {s} toggle {s}", .{
                    widget_style.border.sib,
                    namespace.scroll_hints_key,
                    namespace.toggle_hints_key,
                    widget_style.border.sie,
                }) catch {};
            } else {
                _ = top_layer_.print("{s} {s} more {s}", .{
                    widget_style.border.sib,
                    namespace.scroll_hints_key,
                    widget_style.border.sie,
                }) catch {};
            }
        }
    } else if (deco_box.w > 60) {
        const namespace = keybind.current_namespace();
        top_layer_.cursor_move_yx(@intCast(top_layer_.window.height -| 1), @intCast(4));
        _ = top_layer_.print("{s} {s} toggle, {s} details {s}", .{
            widget_style.border.sib,
            namespace.toggle_hints_key,
            namespace.toggle_details_hints_key,
            widget_style.border.sie,
        }) catch {};
    } else if (deco_box.w > 30) {
        const namespace = keybind.current_namespace();
        top_layer_.cursor_move_yx(@intCast(top_layer_.window.height -| 1), @intCast(4));
        _ = top_layer_.print("{s} {s} to toggle {s}", .{
            widget_style.border.sib,
            namespace.toggle_hints_key,
            widget_style.border.sie,
        }) catch {};
    }
    if (widget_style.padding.top > 0) {
        top_layer_.cursor_move_yx(@intCast(0), @intCast(3));
        if (key_events.len > 0) {
            const title_len = tui.egc_chunk_width(title, 0, 1);
            const key_events_len = tui.egc_chunk_width(key_events, 0, 1);
            const max_title_len = deco_box.w -| 10;
            const prefix_title: []const u8, const prefix_label: []const u8 =
                if (title_len + key_events_len + 9 <= max_title_len)
                    .{ title, " prefix: " }
                else if (key_events_len + 8 <= max_title_len)
                    .{ "", "prefix: " }
                else
                    .{ "", "pref: " };
            _ = top_layer_.print("{s} {s}{s}{s} {s}", .{
                widget_style.border.nib,
                prefix_title,
                prefix_label,
                key_events,
                widget_style.border.nie,
            }) catch {};
        } else {
            _ = top_layer_.print("{s} {s} {s}", .{
                widget_style.border.nib,
                title,
                widget_style.border.nie,
            }) catch {};
        }
    }

    // workaround vaxis.Layer issue
    const top_layer_window = top_layer_.window;
    defer {
        top_layer_.window.y_off = top_layer_window.y_off;
        top_layer_.window.x_off = top_layer_window.x_off;
        top_layer_.window.height = top_layer_window.height;
        top_layer_.window.width = top_layer_window.width;
    }
    top_layer_.window.y_off += widget_style.padding.top;
    top_layer_.window.x_off += widget_style.padding.left;
    top_layer_.window.height -= widget_style.padding.top + widget_style.padding.bottom;
    top_layer_.window.width -= widget_style.padding.left + widget_style.padding.right;

    const plane = &top_layer_;

    const style_base = theme.editor_widget;
    const style_label = theme.editor_widget;
    const style_hint = if (tui.find_scope_style(theme, "entity.name")) |sty| sty.style else style_label;
    plane.set_base_style(style_base);
    plane.erase();
    plane.home();
    plane.set_style(style_label);
    plane.fill(" ");
    plane.home();
    plane.set_style(style_hint);

    for (rows[top..], 0..) |row, y| {
        if (y >= max_items) break;
        plane.cursor_move_yx(@intCast(y), @intCast(1 + max_prefix_len - tui.egc_chunk_width(row.text, 0, 1)));
        _ = plane.print("{s}\u{00A0}", .{row.text}) catch {};
    }

    plane.set_style(style_label);

    for (rows[top..], 0..) |row, y| {
        if (y >= max_items) break;
        plane.cursor_move_yx(@intCast(y), @intCast(max_prefix_len + 3));
        _ = plane.print("{s}", .{row.description}) catch {};
    }

    if (command_len + sources_len == 0) return;
    plane.set_style(if (tui.find_scope_style(theme, "comment")) |sty| sty.style else style_label);
    const command_col = max_prefix_len + 3 + max_description_len + 2;

    for (rows[top..], 0..) |row, y| {
        if (y >= max_items) break;
        plane.cursor_move_yx(@intCast(y), @intCast(command_col));
        _ = plane.print("{s}", .{row.command}) catch {};
        plane.cursor_move_yx(@intCast(y), @intCast(command_col + command_len));
        _ = plane.print("{s}", .{row.sources}) catch {};
    }
}
