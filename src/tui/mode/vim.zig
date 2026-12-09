const std = @import("std");
const Allocator = std.mem.Allocator;
const tp = @import("thespian");
const command = @import("command");
const cmd = command.executeName;

const tui = @import("../tui.zig");

const Buffer = @import("Buffer");
const Cursor = Buffer.Cursor;
const CurSel = @import("../editor.zig").CurSel;
const Editor = @import("../editor.zig").Editor;
const bracket_search_radius = @import("../editor.zig").bracket_search_radius;

var commands: Commands = undefined;

pub fn init() !void {
    var v: void = {};
    try commands.init(&v);
}

pub fn deinit() void {
    commands.deinit();
}

const Commands = command.Collection(cmds_);
const cmds_ = struct {
    pub const Target = void;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn w(_: *void, ctx: Ctx) Result {
        try cmd("save_file", ctx);
    }
    pub const w_meta: Meta = .{ .description = "w (write file)" };

    pub fn @"w!"(_: *void, ctx: Ctx) Result {
        try cmd("force_save_file", ctx);
    }
    pub const @"w!_meta": Meta = .{ .description = "w! (write file, overwriting external changes)" };

    pub fn q(_: *void, ctx: Ctx) Result {
        try cmd("quit", ctx);
    }
    pub const q_meta: Meta = .{ .description = "q (quit)" };

    pub fn @"q!"(_: *void, ctx: Ctx) Result {
        try cmd("quit_without_saving", ctx);
    }
    pub const @"q!_meta": Meta = .{ .description = "q! (quit without saving)" };

    pub fn @"qa!"(_: *void, ctx: Ctx) Result {
        try cmd("quit_without_saving", ctx);
    }
    pub const @"qa!_meta": Meta = .{ .description = "qa! (quit without saving anything)" };

    pub fn wq(_: *void, _: Ctx) Result {
        try cmd("save_file", command.fmt(.{ "then", .{ "quit", .{} } }));
    }
    pub const wq_meta: Meta = .{ .description = "wq (write file and quit)" };

    pub fn x(_: *void, _: Ctx) Result {
        try cmd("save_file", command.fmt(.{ "then", .{ "quit", .{} } }));
    }
    pub const x_meta: Meta = .{ .description = "x (write file and quit)" };

    pub fn @"wq!"(_: *void, ctx: Ctx) Result {
        cmd("force_save_file", ctx) catch {};
        try cmd("quit_without_saving", .empty_from(ctx));
    }
    pub const @"wq!_meta": Meta = .{ .description = "wq! (write file and quit without saving)" };

    pub fn @"e!"(_: *void, ctx: Ctx) Result {
        try cmd("reload_file", ctx);
    }
    pub const @"e!_meta": Meta = .{ .description = "e! (force reload current file)" };

    pub fn bd(_: *void, ctx: Ctx) Result {
        try cmd("close_file", ctx);
    }
    pub const bd_meta: Meta = .{ .description = "bd (Close file)" };

    pub fn bw(_: *void, ctx: Ctx) Result {
        try cmd("delete_buffer", ctx);
    }
    pub const bw_meta: Meta = .{ .description = "bw (Delete buffer)" };

    pub fn bnext(_: *void, ctx: Ctx) Result {
        try cmd("next_tab", ctx);
    }
    pub const bnext_meta: Meta = .{ .description = "bnext (Next buffer/tab)" };

    pub fn bprevious(_: *void, ctx: Ctx) Result {
        try cmd("next_tab", ctx);
    }
    pub const bprevious_meta: Meta = .{ .description = "bprevious (Previous buffer/tab)" };

    pub fn ls(_: *void, ctx: Ctx) Result {
        try cmd("switch_buffers", ctx);
    }
    pub const ls_meta: Meta = .{ .description = "ls (List/switch buffers)" };

    pub fn move_begin_or_add_integer_argument_zero(_: *void, ctx: Ctx) Result {
        return if (@import("keybind").current_integer_argument()) |_|
            command.executeName("add_integer_argument_digit", .fmt(.{0}))
        else
            command.executeName("move_begin", .empty_from(ctx));
    }
    pub const move_begin_or_add_integer_argument_zero_meta: Meta = .{ .description = "Move cursor to beginning of line (vim)" };

    pub fn enter_mode_at_next_char(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }

    pub const enter_mode_at_next_char_meta: Meta = .{ .description = "Move forward one char and change mode" };

    pub fn enter_mode_on_newline_down(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }

    pub const enter_mode_on_newline_down_meta: Meta = .{ .description = "Insert a newline and change mode" };

    pub fn enter_mode_on_newline_up(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }
    pub const enter_mode_on_newline_up_meta: Meta = .{ .description = "Insert a newline above the current line and change mode" };

    pub fn enter_mode_at_line_begin(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }

    pub const enter_mode_at_line_begin_meta: Meta = .{ .description = "Go to line begin and change mode" };

    pub fn enter_mode_at_line_end(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }
    pub const enter_mode_at_line_end_meta: Meta = .{ .description = "Go to line end and change mode" };

    pub fn copy_line(self: *void, ctx: Ctx) Result {
        _ = self; // autofix
        _ = ctx; // autofix
        //TODO
        return undefined;
    }
    pub const copy_line_meta: Meta = .{ .description = "Copies the current line" };

    pub fn cut_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try cut_selections(ed, ctx);
    }
    pub const cut_internal_vim_meta: Meta = .{ .description = "Cut selection or current line (internal)" };

    pub fn copy_internal_vim(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try copy_selections(ed);
    }
    pub const copy_internal_vim_meta: Meta = .{ .description = "Copy selection to internal clipboard (vim)" };

    pub fn copy_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try select_lines_count(ed, root, ctx);
        try copy_selections(ed);
        try tag_linewise();
    }
    pub const copy_lines_internal_vim_meta: Meta = .{ .description = "Copy selected lines to internal clipboard (vim)", .arguments = &.{.integer} };

    pub fn cut_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try select_lines_count(ed, root, ctx);
        try cut_selections(ed, ctx);
        try tag_linewise();
    }
    pub const cut_lines_internal_vim_meta: Meta = .{ .description = "Cut selected lines to internal clipboard (vim)", .arguments = &.{.integer} };

    pub fn change_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const b = try ed.buf_for_update();
        var root = b.root;
        try ed.with_cursels_const(root, select_lines_textobject, ed.metrics);

        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = cursel.selection orelse continue;
            var indent_end = sel.begin;
            move_cursor_first_non_blank(root, &indent_end, ed.metrics);
            const indent = try Editor.copy_selection(root, .{ .begin = sel.begin, .end = indent_end }, ed.allocator, ed.metrics);
            defer ed.allocator.free(indent);

            const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
            clipboard.add_chunk(cut_text);
            // keep one line with the indent of the first changed line
            const line = try std.mem.concat(ed.allocator, u8, &.{ indent, if (ends_with_newline(cut_text)) "\n" else "" });
            defer ed.allocator.free(line);
            if (line.len > 0) root = try ed.insert_line_vim(root, cursel, line, b.allocator);
            move_cursor_first_non_blank(root, &cursel.cursor, ed.metrics);
        };
        try tag_linewise();

        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const change_lines_internal_vim_meta: Meta = .{ .description = "Cut selected lines to internal clipboard and keep an empty line (vim)" };

    pub fn paste_internal_vim_after(_: *void, ctx: Ctx) Result {
        try paste_vim(ctx, .after);
    }
    pub const paste_internal_vim_after_meta: Meta = .{ .description = "Paste from internal clipboard, yanked lines below the current line (vim)" };

    pub fn paste_internal_vim_before(_: *void, ctx: Ctx) Result {
        try paste_vim(ctx, .before);
    }
    pub const paste_internal_vim_before_meta: Meta = .{ .description = "Paste from internal clipboard, yanked lines above the current line (vim)" };

    pub fn paste_internal_vim_replace(_: *void, ctx: Ctx) Result {
        try paste_replace_vim(ctx, .chars, .cut);
    }
    pub const paste_internal_vim_replace_meta: Meta = .{ .description = "Replace selection with internal clipboard, cut the selection (vim)" };

    pub fn paste_internal_vim_replace_keep(_: *void, ctx: Ctx) Result {
        try paste_replace_vim(ctx, .chars, .keep);
    }
    pub const paste_internal_vim_replace_keep_meta: Meta = .{ .description = "Replace selection with internal clipboard, keep the clipboard (vim)" };

    pub fn paste_internal_vim_replace_lines(_: *void, ctx: Ctx) Result {
        try paste_replace_vim(ctx, .lines, .cut);
    }
    pub const paste_internal_vim_replace_lines_meta: Meta = .{ .description = "Replace selected lines with internal clipboard, cut the lines (vim)" };

    pub fn paste_internal_vim_replace_lines_keep(_: *void, ctx: Ctx) Result {
        try paste_replace_vim(ctx, .lines, .keep);
    }
    pub const paste_internal_vim_replace_lines_keep_meta: Meta = .{ .description = "Replace selected lines with internal clipboard, keep the clipboard (vim)" };

    pub fn select_inside_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_word_textobject, ed.metrics);
    }
    pub const select_inside_word_meta: Meta = .{ .description = "Select inside word" };

    pub fn select_around_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_word_textobject, ed.metrics);
    }
    pub const select_around_word_meta: Meta = .{ .description = "Select around word" };

    pub fn select_inside_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_parentheses_textobject, ed.metrics);
    }
    pub const select_inside_parentheses_meta: Meta = .{ .description = "Select inside ()" };

    pub fn select_around_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_parentheses_textobject, ed.metrics);
    }
    pub const select_around_parentheses_meta: Meta = .{ .description = "Select around ()" };

    pub fn select_inside_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_square_brackets_textobject, ed.metrics);
    }
    pub const select_inside_square_brackets_meta: Meta = .{ .description = "Select inside []" };

    pub fn select_around_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_square_brackets_textobject, ed.metrics);
    }
    pub const select_around_square_brackets_meta: Meta = .{ .description = "Select around []" };

    pub fn select_inside_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_angle_brackets_textobject, ed.metrics);
    }
    pub const select_inside_angle_brackets_meta: Meta = .{ .description = "Select inside <>" };

    pub fn select_around_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_angle_brackets_textobject, ed.metrics);
    }
    pub const select_around_angle_brackets_meta: Meta = .{ .description = "Select around <>" };

    pub fn select_inside_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_braces_textobject, ed.metrics);
    }
    pub const select_inside_braces_meta: Meta = .{ .description = "Select inside {}" };

    pub fn select_around_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_braces_textobject, ed.metrics);
    }
    pub const select_around_braces_meta: Meta = .{ .description = "Select around {}" };

    pub fn select_inside_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_single_quotes_textobject, ed.metrics);
    }
    pub const select_inside_single_quotes_meta: Meta = .{ .description = "Select inside ''" };

    pub fn select_around_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_single_quotes_textobject, ed.metrics);
    }
    pub const select_around_single_quotes_meta: Meta = .{ .description = "Select around ''" };

    pub fn select_inside_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_double_quotes_textobject, ed.metrics);
    }
    pub const select_inside_double_quotes_meta: Meta = .{ .description = "Select inside \"\"" };

    pub fn select_around_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_double_quotes_textobject, ed.metrics);
    }
    pub const select_around_double_quotes_meta: Meta = .{ .description = "Select around \"\"" };

    pub fn select_inside_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_backticks_textobject, ed.metrics);
    }
    pub const select_inside_backticks_meta: Meta = .{ .description = "Select inside ``" };

    pub fn select_around_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_backticks_textobject, ed.metrics);
    }
    pub const select_around_backticks_meta: Meta = .{ .description = "Select around ``" };

    pub fn cut_inside_word(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_word_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_word_meta: Meta = .{ .description = "Cut inside word" };

    pub fn cut_around_word(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_word_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_word_meta: Meta = .{ .description = "Cut around word" };

    pub fn cut_inside_parentheses(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_parentheses_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_parentheses_meta: Meta = .{ .description = "Cut inside ()" };

    pub fn cut_around_parentheses(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_parentheses_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_parentheses_meta: Meta = .{ .description = "Cut around ()" };

    pub fn cut_inside_square_brackets(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_square_brackets_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_square_brackets_meta: Meta = .{ .description = "Cut inside []" };

    pub fn cut_around_square_brackets(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_square_brackets_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_square_brackets_meta: Meta = .{ .description = "Cut around []" };

    pub fn cut_inside_angle_brackets(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_angle_brackets_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_angle_brackets_meta: Meta = .{ .description = "Cut inside <>" };

    pub fn cut_around_angle_brackets(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_angle_brackets_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_angle_brackets_meta: Meta = .{ .description = "Cut around <>" };

    pub fn cut_inside_braces(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_braces_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_braces_meta: Meta = .{ .description = "Cut inside {}" };

    pub fn cut_around_braces(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_braces_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_braces_meta: Meta = .{ .description = "Cut around {}" };

    pub fn cut_inside_single_quotes(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_single_quotes_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_single_quotes_meta: Meta = .{ .description = "Cut inside ''" };

    pub fn cut_around_single_quotes(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_single_quotes_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_single_quotes_meta: Meta = .{ .description = "Cut around ''" };

    pub fn cut_inside_double_quotes(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_double_quotes_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_double_quotes_meta: Meta = .{ .description = "Cut inside \"\"" };

    pub fn cut_around_double_quotes(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_double_quotes_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_double_quotes_meta: Meta = .{ .description = "Cut around \"\"" };

    pub fn cut_inside_backticks(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_backticks_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_inside_backticks_meta: Meta = .{ .description = "Cut inside ``" };

    pub fn cut_around_backticks(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_backticks_textobject, ed.metrics);
        try cut_selections(ed, ctx);
    }
    pub const cut_around_backticks_meta: Meta = .{ .description = "Cut around ``" };

    pub fn copy_inside_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_word_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_word_meta: Meta = .{ .description = "Copy inside word" };

    pub fn copy_around_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_word_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_word_meta: Meta = .{ .description = "Copy around word" };

    pub fn copy_inside_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_parentheses_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_parentheses_meta: Meta = .{ .description = "Copy inside ()" };

    pub fn copy_around_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_parentheses_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_parentheses_meta: Meta = .{ .description = "Copy around ()" };

    pub fn copy_inside_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_square_brackets_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_square_brackets_meta: Meta = .{ .description = "Copy inside []" };

    pub fn copy_around_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_square_brackets_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_square_brackets_meta: Meta = .{ .description = "Copy around []" };

    pub fn copy_inside_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_angle_brackets_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_angle_brackets_meta: Meta = .{ .description = "Copy inside <>" };

    pub fn copy_around_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_angle_brackets_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_angle_brackets_meta: Meta = .{ .description = "Copy around <>" };

    pub fn copy_inside_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_braces_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_braces_meta: Meta = .{ .description = "Copy inside {}" };

    pub fn copy_around_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_braces_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_braces_meta: Meta = .{ .description = "Copy around {}" };

    pub fn copy_inside_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_single_quotes_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_single_quotes_meta: Meta = .{ .description = "Copy inside ''" };

    pub fn copy_around_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_single_quotes_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_single_quotes_meta: Meta = .{ .description = "Copy around ''" };

    pub fn copy_inside_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_double_quotes_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_double_quotes_meta: Meta = .{ .description = "Copy inside \"\"" };

    pub fn copy_around_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_double_quotes_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_double_quotes_meta: Meta = .{ .description = "Copy around \"\"" };

    pub fn copy_inside_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_backticks_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_inside_backticks_meta: Meta = .{ .description = "Copy inside ``" };

    pub fn copy_around_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_backticks_textobject, ed.metrics);
        try copy_selections(ed);
    }
    pub const copy_around_backticks_meta: Meta = .{ .description = "Copy around ``" };
};

const PastePlacement = enum { before, after };

fn paste_vim(ctx: command.Context, placement: PastePlacement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    var arg_entry: [1]tui.Clipboard.Entry = undefined;
    const clipboard_entries = try paste_entries(ctx, &arg_entry);

    if (clipboard_entries.len == 0) {
        ed.logger.print("paste: nothing to paste", .{});
        return;
    }

    const b = try ed.buf_for_update();
    var root = b.root;

    var bytes: usize = 0;
    var cursel_idx = ed.cursels.items.len - 1;
    var idx = clipboard_entries.len - 1;
    var before: ?struct { block_row: usize, line_row: usize } = null;
    while (true) {
        const cursel_ = &ed.cursels.items[cursel_idx];
        if (cursel_.*) |*cursel| {
            const entry = clipboard_entries[idx];
            const text = entry.text;
            if (entry.match_meta(linewise)) {
                const same_line = if (before) |prev| cursel.cursor.row == prev.line_row else false;
                if (placement == .before and same_line) cursel.cursor.row = before.?.block_row;
                root = try insert_lines(ed, root, cursel, text, b.allocator, placement);
                const block_lines = std.mem.count(u8, text, "\n") + @intFromBool(!ends_with_newline(text));
                before = if (placement == .before) .{
                    .block_row = cursel.cursor.row,
                    .line_row = (if (same_line) before.?.line_row else cursel.cursor.row) + block_lines,
                } else null;
            } else {
                root = try ed.insert_line_vim(root, cursel, text, b.allocator);
                before = null;
            }
            idx = if (idx == 0) clipboard_entries.len - 1 else idx - 1;
            bytes += text.len;
        }
        if (cursel_idx == 0) break;
        cursel_idx -= 1;
    }
    ed.logger.print("paste: {d} bytes", .{bytes});

    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
    ed.need_render();
}

const ReplaceSelection = enum { chars, lines };
const ReplaceClipboard = enum { cut, keep };

fn paste_replace_vim(ctx: command.Context, selection: ReplaceSelection, mode: ReplaceClipboard) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    var arg_entry: [1]tui.Clipboard.Entry = undefined;
    const clipboard_entries = try paste_entries(ctx, &arg_entry);

    if (clipboard_entries.len == 0) {
        ed.logger.print("paste: nothing to paste", .{});
        return;
    }

    const clipboard = tui.clipboard();
    const b = try ed.buf_for_update();
    var root = b.root;
    if (selection == .lines)
        try ed.with_cursels_const(root, select_lines_textobject, ed.metrics);

    var cut_texts: std.ArrayList([]const u8) = .empty;
    defer {
        for (cut_texts.items) |text| clipboard.allocator.free(text);
        cut_texts.deinit(ed.allocator);
    }

    var bytes: usize = 0;
    var cursel_idx = ed.cursels.items.len - 1;
    var idx = clipboard_entries.len - 1;
    while (true) {
        const cursel_ = &ed.cursels.items[cursel_idx];
        if (cursel_.*) |*cursel| {
            const entry = clipboard_entries[idx];
            var cut_text: []const u8 = &.{};
            if (cursel.selection) |_| {
                try cut_texts.ensureUnusedCapacity(ed.allocator, 1);
                cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
                cut_texts.appendAssumeCapacity(cut_text);
            }
            root = try replace_selection(ed, root, cursel, entry, cut_text, selection, b.allocator);
            idx = if (idx == 0) clipboard_entries.len - 1 else idx - 1;
            bytes += entry.text.len;
        }
        if (cursel_idx == 0) break;
        cursel_idx -= 1;
    }
    ed.logger.print("paste: {d} bytes", .{bytes});

    if (mode == .cut and cut_texts.items.len > 0) {
        clipboard.start_group();
        var i = cut_texts.items.len;
        while (i > 0) {
            i -= 1;
            clipboard.add_chunk(cut_texts.items[i]);
        }
        cut_texts.clearRetainingCapacity();
        if (selection == .lines) try tag_linewise();
    }

    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
    ed.need_render();
}

fn replace_selection(ed: *Editor, root: Buffer.Root, cursel: *CurSel, entry: tui.Clipboard.Entry, cut_text: []const u8, selection: ReplaceSelection, allocator: Allocator) !Buffer.Root {
    const text = entry.text;
    const cursor = &cursel.cursor;
    switch (selection) {
        .chars => {
            if (!entry.match_meta(linewise))
                return ed.insert_line_vim(root, cursel, text, allocator);
            const lines = try std.mem.concat(ed.allocator, u8, &.{ "\n", text, if (ends_with_newline(text)) "" else "\n" });
            defer ed.allocator.free(lines);
            const root_ = try ed.insert_line_vim(root, cursel, lines, allocator);
            cursor.row += 1;
            move_cursor_first_non_blank(root_, cursor, ed.metrics);
            return root_;
        },
        .lines => {
            const lines = if (ends_with_newline(cut_text))
                try std.mem.concat(ed.allocator, u8, &.{ text, if (ends_with_newline(text)) "" else "\n" })
            else
                try ed.allocator.dupe(u8, if (ends_with_newline(text)) text[0 .. text.len - 1] else text);
            defer ed.allocator.free(lines);
            const root_ = try ed.insert_line_vim(root, cursel, lines, allocator);
            move_cursor_first_non_blank(root_, cursor, ed.metrics);
            return root_;
        },
    }
}

fn paste_entries(ctx: command.Context, arg_entry: *[1]tui.Clipboard.Entry) ![]const tui.Clipboard.Entry {
    var text: []const u8 = undefined;
    if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&text)})) {
        arg_entry[0] = .{ .text = text };
        return arg_entry;
    }
    return tui.clipboard().get_group(0);
}

fn ends_with_newline(text: []const u8) bool {
    return text.len > 0 and text[text.len - 1] == '\n';
}

fn move_cursor_first_non_blank(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) void {
    cursor.move_begin();
    while (is_tab_or_space_at_cursor(root, cursor, metrics))
        cursor.move_right(root, metrics) catch break;
}

const linewise = .{ "vim", "linewise" };

fn cut_selections(ed: *Editor, ctx: command.Context) command.Result {
    const primary = ed.get_primary();
    const b = ed.buf_for_update() catch return;
    var root = b.root;
    const clipboard = tui.clipboard();
    clipboard.start_group();
    if (ed.cursels.items.len == 1 and primary.selection == null)
        try ed.select_line_at_cursor(root, primary, .include_eol);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
        clipboard.add_chunk(cut_text);
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
}

fn copy_selections(ed: *Editor) command.Result {
    const root = ed.buf_root() catch return;
    const clipboard = tui.clipboard();
    clipboard.start_group();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel|
        clipboard.add_chunk(try Editor.copy_selection(root, sel, clipboard.allocator, ed.metrics));
}

fn tag_linewise() error{OutOfMemory}!void {
    const clipboard = tui.clipboard();
    try clipboard.group_add_meta(clipboard.current_group(), linewise);
}

fn insert_lines(ed: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator, placement: PastePlacement) !Buffer.Root {
    var root_ = if (cursel.selection) |_| try ed.delete_selection(root, cursel, allocator) else root;
    const cursor = &cursel.cursor;
    switch (placement) {
        .before => {
            cursor.move_begin();
            const lines = try std.mem.concat(ed.allocator, u8, &.{ text, if (ends_with_newline(text)) "" else "\n" });
            defer ed.allocator.free(lines);
            root_ = try ed.insert_line_vim(root_, cursel, lines, allocator);
        },
        .after => {
            // insert at the end of the current line so this also works on a last line without a newline
            cursor.move_end(root_, ed.metrics);
            const lines = try std.mem.concat(ed.allocator, u8, &.{ "\n", if (ends_with_newline(text)) text[0 .. text.len - 1] else text });
            defer ed.allocator.free(lines);
            root_ = try ed.insert_line_vim(root_, cursel, lines, allocator);
            cursor.row += 1;
        },
    }
    // like vim, leave the cursor on the first non-blank of the first pasted line
    move_cursor_first_non_blank(root_, cursor, ed.metrics);
    return root_;
}

fn select_lines_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
    const sel = cursel.enable_selection(root, metrics);
    sel.normalize();
    sel.begin.move_begin();
    sel.end.move_end(root, metrics);
    sel.end.move_right(root, metrics) catch {}; // may be impossible to get eol (e.g., we're at eof)
}

fn select_lines_count(ed: *Editor, root: Buffer.Root, ctx: command.Context) error{Stop}!void {
    var count: usize = 1;
    _ = ctx.args.match(.{tp.extract(&count)}) catch false;
    if (count > 1) for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (cursel.selection != null) continue;
        const sel = cursel.enable_selection(root, ed.metrics);
        for (1..count) |_| {
            sel.end.move_end(root, ed.metrics);
            sel.end.move_right(root, ed.metrics) catch break;
        }
    };
    try ed.with_cursels_const(root, select_lines_textobject, ed.metrics);
}

fn is_tab_or_space(c: []const u8) bool {
    return (c[0] == ' ') or (c[0] == '\t');
}

fn is_tab_or_space_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return cursor.test_at(root, is_tab_or_space, metrics);
}
fn is_not_tab_or_space_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return !cursor.test_at(root, is_tab_or_space, metrics);
}

fn select_inside_word_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_word_textobject(root, cursel, metrics, .inside);
}

fn select_around_word_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_word_textobject(root, cursel, metrics, .around);
}

fn select_word_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics, scope: enum { inside, around }) !void {
    var prev = cursel.cursor;
    var next = cursel.cursor;

    if (cursel.cursor.test_at(root, Editor.is_non_word_char, metrics)) {
        if (cursel.cursor.test_at(root, Editor.is_whitespace_or_eol, metrics)) {
            Editor.move_cursor_left_until(root, &prev, Editor.is_non_whitespace_at_cursor, metrics);
            Editor.move_cursor_right_until(root, &next, Editor.is_non_whitespace_at_cursor, metrics);
        } else {
            Editor.move_cursor_left_until(root, &prev, Editor.is_whitespace_or_eol_at_cursor, metrics);
            Editor.move_cursor_right_until(root, &next, Editor.is_whitespace_or_eol_at_cursor, metrics);
        }
        prev.move_right(root, metrics) catch {};
    } else {
        Editor.move_cursor_left_until(root, &prev, Editor.is_word_boundary_left_vim, metrics);
        Editor.move_cursor_right_until(root, &next, Editor.is_word_boundary_right_vim, metrics);
        next.move_right(root, metrics) catch {};
    }

    if (scope == .around) {
        const inside_prev = prev;
        const inside_next = next;

        if (next.test_at(root, is_tab_or_space, metrics)) {
            Editor.move_cursor_right_until(root, &next, is_not_tab_or_space_at_cursor, metrics);
        } else {
            next = inside_next;
            prev.move_left(root, metrics) catch {};
            if (prev.test_at(root, is_tab_or_space, metrics)) {
                Editor.move_cursor_left_until(root, &prev, is_not_tab_or_space_at_cursor, metrics);
                prev.move_right(root, metrics) catch {};
            } else {
                prev = inside_prev;
            }
        }
    }

    const sel = cursel.enable_selection(root, metrics);
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn select_inside_parentheses_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "(", ")", .inside);
}

fn select_around_parentheses_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "(", ")", .around);
}

fn select_inside_square_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "[", "]", .inside);
}

fn select_around_square_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "[", "]", .around);
}

fn select_inside_angle_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "<", ">", .inside);
}

fn select_around_angle_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "<", ">", .around);
}

fn select_inside_braces_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "{", "}", .inside);
}

fn select_around_braces_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "{", "}", .around);
}

fn select_inside_single_quotes_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "'", "'", .inside);
}

fn select_around_single_quotes_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "'", "'", .around);
}

fn select_inside_double_quotes_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "\"", "\"", .inside);
}

fn select_around_double_quotes_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "\"", "\"", .around);
}

fn select_inside_backticks_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "`", "`", .inside);
}

fn select_around_backticks_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "`", "`", .around);
}

fn select_scope_textobject(
    root: Buffer.Root,
    cursel: *CurSel,
    metrics: Buffer.Metrics,
    opening_char: []const u8,
    closing_char: []const u8,
    scope: enum { inside, around },
) !void {
    const current = cursel.cursor;
    var prev = cursel.cursor;
    var next = cursel.cursor;

    if (std.mem.eql(u8, opening_char, closing_char)) {
        const opening_pos, const closing_pos =
            try Editor.find_quote_pair(root, current, metrics, opening_char);

        prev.row = opening_pos[0];
        prev.col = opening_pos[1];
        next.row = closing_pos[0];
        next.col = closing_pos[1];
    } else {
        const bracket_egc, _, _ = root.egc_at(current.row, current.col, metrics) catch {
            return error.Stop;
        };

        if (std.mem.eql(u8, bracket_egc, opening_char)) {
            const closing_row, const closing_col =
                try Editor.match_bracket(root, current, metrics);

            prev = current;
            next.row = closing_row;
            next.col = closing_col;
        } else if (std.mem.eql(u8, bracket_egc, closing_char)) {
            const opening_row, const opening_col =
                try Editor.match_bracket(root, current, metrics);

            prev.row = opening_row;
            prev.col = opening_col;
            next = current;
        } else {
            const pair = find_bracket_pair(root, cursel, metrics, .left, opening_char) catch blk: {
                break :blk try find_bracket_pair(root, cursel, metrics, .right, opening_char);
            };

            prev.row = pair[0][0];
            prev.col = pair[0][1];
            next.row = pair[1][0];
            next.col = pair[1][1];
        }
    }

    prev.move_right(root, metrics) catch {};

    if (scope == .around) {
        prev.move_left(root, metrics) catch {};
        next.move_right(root, metrics) catch {};
    }

    const sel = cursel.enable_selection(root, metrics);
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn find_bracket_pair(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics, direction: enum { left, right }, char: []const u8) error{Stop}!struct { struct { usize, usize }, struct { usize, usize } } {
    const start = cursel.cursor;
    var moving_cursor = cursel.cursor;

    var i: usize = 0;
    while (i < bracket_search_radius) : (i += 1) {
        switch (direction) {
            .left => try moving_cursor.move_left(root, metrics),
            .right => try moving_cursor.move_right(root, metrics),
        }

        const curr_egc, _, _ = root.egc_at(moving_cursor.row, moving_cursor.col, metrics) catch {
            return error.Stop;
        };
        if (std.mem.eql(u8, char, curr_egc)) {
            const closing_row, const closing_col = try Editor.match_bracket(root, moving_cursor, metrics);

            switch (direction) {
                .left => if (closing_row > start.row or (closing_row == start.row and closing_col > start.col)) {
                    return .{ .{ moving_cursor.row, moving_cursor.col }, .{ closing_row, closing_col } };
                } else {
                    continue;
                },
                .right => {
                    return .{ .{ moving_cursor.row, moving_cursor.col }, .{ closing_row, closing_col } };
                },
            }
        }
    }

    return error.Stop;
}
