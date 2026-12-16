const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const command = @import("command");
const project_manager = @import("project_manager");

const tui = @import("../../tui.zig");
const Widget = @import("../../Widget.zig");
pub const Type = @import("palette.zig").Create(@This());
const module_name = @typeName(@This());
const TaskRunner = @import("config").TaskRunner;

pub const label = "Run a task";
pub const name = " task";
pub const description = "task";
pub const preserve_entry_order = true;

pub const Entry = struct {
    label: []const u8,
    command: ?[]const u8 = null,
};

pub fn deinit(palette: *Type) void {
    clear_entries(palette);
}

pub fn load_entries(palette: *Type) !usize {
    const rsp = try project_manager.request_tasks(palette.allocator);
    defer palette.allocator.free(rsp.buf);
    var iter: []const u8 = rsp.buf;
    var len = try cbor.decodeArrayHeader(&iter);
    var longest: usize = 0;
    while (len > 0) : (len -= 1) {
        var task: []const u8 = undefined;
        if (!try cbor.matchValue(&iter, cbor.extract(&task))) return error.InvalidTaskMessageField;
        (try palette.entries.addOne(palette.allocator)).* = .{ .label = try palette.allocator.dupe(u8, task) };
        longest = @max(longest, task.len);
    }
    const hints = palette.mode.keybind_hints();
    var longest_hint: usize = 0;
    longest_hint = @max(longest_hint, try add_palette_command(palette, "palette_menu_insert", hints, "Add task"));
    longest_hint = @max(longest_hint, try add_palette_command(palette, "palette_menu_delete_item", hints, "Delete task"));
    return longest_hint - @min(longest_hint, longest) + 3;
}

fn add_palette_command(palette: *Type, command_name: []const u8, hints: *const tui.KeybindHints, label_override: []const u8) !usize {
    const id = command.get_id(command_name) orelse return 0;
    var width: usize = 0;
    if (command.get_icon(id)) |icon| width += tui.egc_chunk_width(icon, 0, 1);
    if (label_override.len > 0) {
        width += tui.egc_chunk_width(label_override, 0, 1) + 1;
    } else if (command.get_description(id)) |desc| {
        width += tui.egc_chunk_width(desc, 0, 1) + 1;
    }
    if (hints.get(command_name)) |hint| width += tui.egc_chunk_width(hint, 0, 1);
    (try palette.entries.addOne(palette.allocator)).* = .{
        .label = try palette.allocator.dupe(u8, label_override),
        .command = command_name,
    };
    return width;
}

pub fn clear_entries(palette: *Type) void {
    for (palette.entries.items) |entry|
        palette.allocator.free(entry.label);
    palette.entries.clearRetainingCapacity();
}

pub fn skip_entry(entry: *const Entry) bool {
    return entry.command != null;
}

// Uprank exact task matches
pub fn score_bonus(entry: *const Entry, query: []const u8) i32 {
    return if (std.ascii.eqlIgnoreCase(entry.label, query)) 1000 else 0;
}

pub fn add_list_box_entry(palette: *Type, entry: *Entry, matches: ?[]const usize) !void {
    var value: std.Io.Writer.Allocating = .init(palette.allocator);
    defer value.deinit();
    const writer = &value.writer;
    try cbor.writeValue(writer, entry);
    try cbor.writeValue(writer, matches orelse &[_]usize{});
    try palette.list_box.add_item_with_handler(value.written(), select);
    palette.items += 1;
}

pub fn on_render_list_box(palette: *Type, button: *Type.ButtonType, theme: *const Widget.Theme, selected: bool) bool {
    var entry: Entry = undefined;
    var iter = button.opts.label; // label contains cbor entry object and matches
    if (!(cbor.matchValue(&iter, cbor.extract(&entry)) catch false))
        entry.label = "#ERROR#";

    const style_base = theme.editor_widget;
    const style_label =
        if (button.active)
            theme.editor_cursor
        else if (button.hover or selected)
            theme.editor_selection
        else if (entry.command) |_|
            theme.input_placeholder
        else
            theme.editor_widget;

    const style_hint = if (tui.find_scope_style(theme, "entity.name")) |sty| sty.style else style_label;
    button.plane.set_base_style(style_base);
    button.plane.erase();
    button.plane.home();
    button.plane.set_style(style_label);
    button.plane.fill(" ");
    button.plane.home();

    button.plane.set_style(style_hint);
    tui.render_pointer(&button.plane, selected);

    button.plane.set_style(style_label);
    if (entry.command) |command_name| blk: {
        button.plane.set_style(style_hint);
        var label_: std.Io.Writer.Allocating = .init(palette.allocator);
        defer label_.deinit();

        const id = command.get_id(command_name) orelse break :blk;
        if (command.get_icon(id)) |icon|
            label_.writer.print("{s}  ", .{icon}) catch {};
        if (entry.label.len > 0) {
            label_.writer.print("{s}", .{entry.label}) catch {};
        } else if (command.get_description(id)) |desc| {
            label_.writer.print("{s}", .{desc}) catch {};
        }
        _ = button.plane.print("{s} ", .{label_.written()}) catch {};

        const hints = if (tui.input_mode()) |m| m.keybind_hints() else @panic("no keybind hints");
        if (hints.get(command_name)) |hint|
            _ = button.plane.print_aligned_right(0, "{s} ", .{hint}) catch {};
    } else {
        _ = button.plane.print("{s} ", .{entry.label}) catch {};
    }

    var index: usize = 0;
    var len = cbor.decodeArrayHeader(&iter) catch return false;
    while (len > 0) : (len -= 1) {
        if (cbor.matchValue(&iter, cbor.extract(&index)) catch break) {
            tui.render_match_cell(&button.plane, 0, index + 2, theme) catch break;
        } else break;
    }
    return false;
}

fn select(list_box: **Type.ListBoxType, button: *Type.ButtonType, _: Type.Pos) void {
    var entry: Entry = undefined;
    var iter = button.opts.label;
    if (!(cbor.matchValue(&iter, cbor.extract(&entry)) catch false)) return;
    const activate = list_box.*.opts.ctx.activate;
    list_box.*.opts.ctx.activate = .normal;
    if (entry.command) |command_name| {
        const hints = if (tui.input_mode()) |m| m.keybind_hints() else return;
        if (hints.get(command_name)) |hint| {
            if (std.mem.eql(u8, "palette_menu_insert", command_name))
                std.log.info("type command and press {s}", .{hint})
            else
                std.log.info("select task and press {s}", .{hint});
        }
    } else {
        tp.self_pid().send(.{ "cmd", "exit_overlay_mode" }) catch |e| list_box.*.opts.ctx.logger.err(module_name, e);
        project_manager.add_task(entry.label) catch {};
        run_task(activate, entry.label) catch |e| list_box.*.opts.ctx.logger.err(module_name, e);
    }
}

pub fn run_task(activate: Type.ActivateMode, task: []const u8) !void {
    return call_runner(get_runner(activate), task);
}
pub const activate_query = run_task;
pub const insert = run_task;

pub fn get_runner(activate: Type.ActivateMode) TaskRunner {
    const runner = tui.config().task_runner;
    return switch (activate) {
        .normal => runner,
        .alternate => switch (runner) {
            .buffer => .terminal,
            .terminal => .buffer,
        },
    };
}

pub fn call_runner(runner: TaskRunner, task: []const u8) !void {
    return switch (runner) {
        .buffer => tp.self_pid().send(.{ "cmd", "run_task", .{task} }),
        .terminal => tp.self_pid().send(.{ "cmd", "run_task_in_terminal", .{ task, tui.config().task_terminal_on_exit } }),
    };
}

pub fn delete_item(list_box: *Type.ListBoxType, button: *Type.ButtonType) bool {
    var entry: Entry = undefined;
    var iter = button.opts.label;
    if (!(cbor.matchValue(&iter, cbor.extract(&entry)) catch false)) return false;
    command.executeName("delete_task", command.fmt(.{entry.label})) catch |e| list_box.*.opts.ctx.logger.err(module_name, e);
    return true; //refresh list
}
