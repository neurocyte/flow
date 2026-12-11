const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const root = @import("soft_root").root;
const command = @import("command");
const Buffer = @import("Buffer");
const CompletionItemKind = @import("lsp_types").CompletionItemKind;

const tui = @import("../../tui.zig");
pub const Type = @import("palette.zig").Create(@This());
const ed = @import("../../editor.zig");
const module_name = @typeName(@This());
const Widget = @import("../../Widget.zig");

const Values = @import("completion_dropdown.zig").Values;
const get_values = @import("completion_dropdown.zig").get_values;
const get_query_selection = @import("completion_dropdown.zig").get_query_selection;
const get_insert_mode = @import("completion_dropdown.zig").get_insert_mode;
const get_insert_selection = @import("completion_dropdown.zig").get_insert_selection;
const show_info_panel = @import("completion_dropdown.zig").show_info_panel;
const dupe_selected_item = @import("completion_dropdown.zig").dupe_selected_item;
const select_item = @import("completion_dropdown.zig").select_item;
const update_pending_header = @import("completion_dropdown.zig").update_pending_header;

pub const label = "Select completion";
pub const name = "completion";
pub const description = "completions";
pub const icon = "󱎸  ";
pub const modal_dim = false;
pub const placement = .top_right;

pub const Entry = struct {
    label: []const u8,
    sort_text: []const u8,
    priority: i32,
    cbor: cbor.Raw,
};

pub const ValueType = struct {
    start: ed.CurSel = .{},
    query: ?Buffer.Selection = null,
    data: []const u8 = &.{},
    tag_cols: usize = 0,
    commands: command.Collection(cmds) = undefined,
};
pub const defaultValue: ValueType = .{};

threadlocal var max_description: usize = 0;

pub fn load_entries(palette: *Type) !usize {
    const editor = tui.get_active_editor() orelse return error.NotFound;
    try palette.value.commands.init(palette);
    errdefer palette.value.commands.deinit();
    const longest_hint = try load_items(palette, editor);
    try update_pending_header(palette, editor, 1);
    return longest_hint;
}

fn load_items(palette: *Type, editor: *ed.Editor) !usize {
    max_description = 0;
    var max_label_len: usize = 0;
    palette.value.start = editor.get_primary().*;
    palette.allocator.free(palette.value.data);
    palette.value.data = &.{};
    palette.value.data = try editor.completions.dupe_items(palette.allocator);
    var iter: []const u8 = palette.value.data;
    while (iter.len > 0) {
        var cbor_item: cbor.Raw = .empty;
        if (!try cbor.matchValue(&iter, cbor.extract(&cbor_item))) return error.BadCompletion;
        const values = get_values(cbor_item);

        if (palette.value.query == null) if (get_query_selection(editor, values)) |query| {
            palette.value.query = query;
        };
        const item = (try palette.entries.addOne(palette.allocator));
        item.* = .{
            .cbor = cbor_item,
            .label = values.label,
            .sort_text = values.sort_text,
            .priority = ed.Editor.CompletionItemSource.of(values.item).source().priority(),
        };

        var lines = std.mem.splitScalar(u8, values.label_description, '\n');
        const label_description_len = if (lines.next()) |desc| desc.len else values.label_description.len;

        max_label_len = @max(max_label_len, item.label.len);
        max_description = @max(max_description, label_description_len + values.label_detail.len);
    }

    const less_fn = struct {
        fn less_fn(_: void, lhs: Entry, rhs: Entry) bool {
            if (lhs.priority != rhs.priority) return lhs.priority > rhs.priority;
            const sort_text_equal = std.mem.eql(u8, lhs.sort_text, rhs.sort_text);
            const lhs_str = if (!sort_text_equal and lhs.sort_text.len > 0) lhs.sort_text else lhs.label;
            const rhs_str = if (!sort_text_equal and rhs.sort_text.len > 0) rhs.sort_text else rhs.label;
            return std.mem.order(u8, lhs_str, rhs_str) == .lt;
        }
    }.less_fn;
    std.mem.sort(Entry, palette.entries.items, {}, less_fn);
    palette.value.tag_cols = editor.completions.tag_cols();

    if (palette.value.tag_cols > 0) max_description += palette.value.tag_cols + 1;
    max_description = @min(max_description, tui.screen().w -| max_label_len -| 10);
    return @max(max_description, if (max_label_len > label.len + 3) 0 else label.len + 3 - max_label_len);
}

pub fn initial_query(palette: *Type, allocator: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return if (palette.value.query) |query| blk: {
        const editor = tui.get_active_editor() orelse break :blk allocator.dupe(u8, "");
        const sel: Buffer.Selection = .{ .begin = query.begin, .end = palette.value.start.cursor };
        break :blk editor.get_selection(sel, allocator) catch break :blk allocator.dupe(u8, "");
    } else allocator.dupe(u8, "");
}

pub fn deinit(palette: *Type) void {
    if (tui.get_active_editor()) |editor| editor.completion_closed();
    palette.allocator.free(palette.value.data);
    palette.value.commands.deinit();
}

pub fn clear_entries(palette: *Type) void {
    palette.entries.clearRetainingCapacity();
}

pub fn add_list_box_entry(palette: *Type, entry: *Entry, matches: ?[]const usize) !void {
    var value: std.Io.Writer.Allocating = .init(palette.allocator);
    defer value.deinit();
    const writer = &value.writer;
    try cbor.writeValue(writer, entry.cbor);
    try cbor.writeValue(writer, matches orelse &[_]usize{});
    try palette.list_box.add_item_with_handler(value.written(), select);
    palette.items += 1;
}

pub fn on_render_list_box(palette: *Type, button: *Type.ButtonType, theme: *const Widget.Theme, selected: bool) bool {
    var item_cbor: cbor.Raw = .empty;
    var matches_cbor: cbor.Raw = .empty;

    var iter = button.opts.label;
    if (!(cbor.matchValue(&iter, cbor.extract(&item_cbor)) catch false)) return false;
    if (!(cbor.matchValue(&iter, cbor.extract(&matches_cbor)) catch false)) return false;

    const values = get_values(item_cbor);
    const icon_: []const u8 = values.kind.icon();
    const color: Widget.Theme.Color = .{ .color = 0x0 };

    return tui.render_symbol_color(
        &button.plane,
        0,
        values.label,
        icon_,
        color,
        values.label_detail,
        values.label_description,
        matches_cbor,
        button.active,
        selected,
        button.hover,
        theme,
        &.{},
        &.{},
        &.{},
        if (palette.value.tag_cols > 0) ed.Editor.CompletionItemSource.of(values.item).source().tag() else "",
        palette.value.tag_cols,
    );
}

pub fn compare_entries(lhs: *const Entry, rhs: *const Entry) bool {
    if (lhs.priority != rhs.priority) return lhs.priority > rhs.priority;
    return lhs.label.len < rhs.label.len;
}

pub fn complete(palette: *Type, _: ?*Type.ButtonType) !void {
    palette.list_box.activate_selected();
}

fn select(list_box: **Type.ListBoxType, button: *Type.ButtonType, _: Type.Pos) void {
    const palette = list_box.*.opts.ctx;
    const values = get_values(.{ .bytes = button.opts.label });
    const editor = tui.get_active_editor() orelse return;
    if (palette.activate == .alternate)
        editor.get_primary().selection = get_insert_selection(editor, get_insert_mode(palette.activate), values, palette.value.query);
    const text = if (values.insertText.len > 0)
        values.insertText
    else if (values.textEdit_newText.len > 0)
        values.textEdit_newText
    else
        values.label;
    const ctx: command.Context = .empty();
    editor.insert_completion_at_cursor(text, values.insertTextFormat, values.additionalTextEdits, values.item, ctx.now) catch |e| list_box.*.opts.ctx.logger.err(module_name, e);
    editor.completion_accepted(values.token, values.item, values.label);
    const mv = tui.mainview() orelse return;
    mv.cancel_info_content() catch {};
    tp.self_pid().send(.{ "cmd", "exit_overlay_mode" }) catch |e| list_box.*.opts.ctx.logger.err(module_name, e);
}

pub fn updated(palette: *Type, button_: ?*Type.ButtonType) !void {
    const button = button_ orelse return cancel(palette, .empty());
    const values = get_values(.{ .bytes = button.opts.label });
    const editor = tui.get_active_editor() orelse return error.NotFound;
    editor.get_primary().selection = switch (palette.preview) {
        .normal => get_query_selection(editor, values),
        .alternate => get_insert_selection(editor, get_insert_mode(palette.preview), values, palette.value.query),
    };
    editor.resolve_completion(values.item, values.additionalTextEdits);

    const mv = tui.mainview() orelse return;
    try show_info_panel(palette.allocator, mv, values);
}

pub fn cancel(palette: *Type, _: command.Context) !void {
    const editor = tui.get_active_editor() orelse return;
    editor.get_primary().selection = palette.value.start.selection;
    const mv = tui.mainview() orelse return;
    mv.cancel_info_content() catch {};
}

const cmds = struct {
    pub const Target = Type;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn completion_overlay_cancel(palette: *Type, ctx: Ctx) Result {
        try cancel(palette, ctx);
        try command.executeName("exit_overlay_mode", .empty_from(ctx));
    }
    pub const completion_overlay_cancel_meta: Meta = .{};

    pub fn update_completion(palette: *Type, ctx: Ctx) Result {
        var kind: ed.Editor.CompletionUpdate = .new;
        _ = try ctx.args.match(.{tp.extract(&kind)});
        const selected = try dupe_selected_item(palette, palette.allocator);
        defer if (selected) |item| palette.allocator.free(item.bytes);
        const editor = tui.get_active_editor() orelse return;
        clear_entries(palette);
        palette.longest_hint = try load_items(palette, editor);
        try update_pending_header(palette, editor, 1);
        try palette.start_query(0);
        if (kind == .merge) if (selected) |item| select_item(palette, item);
    }
    pub const update_completion_meta: Meta = .{ .arguments = &.{.string} };

    pub fn update_completion_pending(palette: *Type, _: Ctx) Result {
        try update_pending_header(palette, tui.get_active_editor() orelse return, 1);
        palette.refresh_rows();
    }
    pub const update_completion_pending_meta: Meta = .{};
};
