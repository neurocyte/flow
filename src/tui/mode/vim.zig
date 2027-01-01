const std = @import("std");
const Allocator = std.mem.Allocator;
const tp = @import("thespian");
const cbor = @import("cbor");
const command = @import("command");
const cmd = command.executeName;

const tui = @import("../tui.zig");
const SessionContext = @import("SessionContext");

const Buffer = @import("Buffer");
const Cursor = Buffer.Cursor;
const Selection = Buffer.Selection;
const CurSel = @import("../editor.zig").CurSel;
const Editor = @import("../editor.zig").Editor;
const bracket_search_radius = @import("../editor.zig").bracket_search_radius;

const State = struct {
    commands: Commands = undefined,
    visual_areas: [16]VisualAreas = @splat(.{}),
    mouse_drag_unit: enum { char, word, line } = .char,
    mouse_word: VisualRange = .{ .anchor = .{}, .head = .{} },
    mouse_line_row: usize = 0,
    pending_replace: struct { mode: ReplaceMode, count: usize } = .{ .mode = .normal, .count = 1 },
    operator_count: struct { before: usize = 1, after: usize = 0 } = .{},
    last_char_target: ?CharTarget = null,
    pending_char_motion: struct { motion: CharMotion, op: CharMotionOp, count: usize } = .{ .motion = .f, .op = .move, .count = 1 },
    char_find: struct { target: CharTarget, count: usize, repeat: bool } = undefined,
    join_rows: std.ArrayList(usize) = .empty,
    insert_repeat: struct { count: usize = 1, start: Cursor = .{}, lines: bool = false } = .{},

    pub fn deinit(self: *State, allocator: Allocator) void {
        self.join_rows.deinit(allocator);
    }
};

fn state() *State {
    return SessionContext.current().state(State);
}

pub fn init() !void {
    var v: void = {};
    try state().commands.init(&v);
}

pub fn deinit() void {
    state().commands.deinit();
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
        try cmd("previous_tab", ctx);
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

    pub fn enter_mode_at_next_char(_: *void, _: Ctx) Result {
        //TODO
        return undefined;
    }

    pub const enter_mode_at_next_char_meta: Meta = .{ .description = "Move forward one char and change mode" };

    pub fn enter_mode_on_newline_down(_: *void, _: Ctx) Result {
        //TODO
        return undefined;
    }

    pub const enter_mode_on_newline_down_meta: Meta = .{ .description = "Insert a newline and change mode" };

    pub fn enter_mode_on_newline_up(_: *void, _: Ctx) Result {
        //TODO
        return undefined;
    }
    pub const enter_mode_on_newline_up_meta: Meta = .{ .description = "Insert a newline above the current line and change mode" };

    pub fn enter_mode_at_line_begin(_: *void, _: Ctx) Result {
        //TODO
        return undefined;
    }

    pub const enter_mode_at_line_begin_meta: Meta = .{ .description = "Go to line begin and change mode" };

    pub fn enter_mode_at_line_end(_: *void, _: Ctx) Result {
        //TODO
        return undefined;
    }
    pub const enter_mode_at_line_end_meta: Meta = .{ .description = "Go to line end and change mode" };

    pub fn copy_line(_: *void, _: Ctx) Result {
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

    pub fn move_left_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_left_vim);
    }
    pub const move_left_vim_meta: Meta = .{ .description = "Move cursor left (vim)", .arguments = &.{.integer} };

    pub fn exit_insert_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try remove_unused_indent(ed, ctx);
        try repeat_insert(ed, ctx);
        if (try visual_block_insert_exit(ed, ctx)) return ed.clamp(ctx.now);
        try move_cursors(ctx, move_cursor_left_vim);
    }
    pub const exit_insert_vim_meta: Meta = .{ .description = "Move the cursor for the end of insert mode (vim)" };

    pub fn insert_count_vim(_: *void, _: Ctx) Result {
        state().insert_repeat = .{ .count = take_count() orelse 1 };
    }
    pub const insert_count_vim_meta: Meta = .{ .description = "Take the count for the next insert (vim)" };

    pub fn insert_start_vim(_: *void, ctx: Ctx) Result {
        var kind: []const u8 = "text";
        _ = try ctx.args.match(.{tp.extract(&kind)});
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const cursor = ed.get_primary().cursor;
        state().insert_repeat.lines = std.mem.eql(u8, kind, "lines");
        state().insert_repeat.start = if (state().insert_repeat.lines) .{ .row = cursor.row } else cursor;
    }
    pub const insert_start_vim_meta: Meta = .{ .description = "Mark the start of an insert for its count (vim)", .arguments = &.{.string} };

    pub fn insert_line_after_vim(_: *void, ctx: Ctx) Result {
        try insert_line_vim_indented(ctx, .after);
    }
    pub const insert_line_after_vim_meta: Meta = .{ .description = "Insert a line after the cursor line with its indent (vim)" };

    pub fn insert_line_before_vim(_: *void, ctx: Ctx) Result {
        try insert_line_vim_indented(ctx, .before);
    }
    pub const insert_line_before_vim_meta: Meta = .{ .description = "Insert a line before the cursor line with its indent (vim)" };

    pub fn insert_line_break_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try cmd("smart_insert_line", ctx);
        const root = try ed.buf_root();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| mark_unused_indent(root, cursel, ed.metrics);
    }
    pub const insert_line_break_vim_meta: Meta = .{ .description = "Insert a line break (vim insert)" };

    pub fn move_right_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_right_vim);
    }
    pub const move_right_vim_meta: Meta = .{ .description = "Move cursor right (vim)", .arguments = &.{.integer} };

    pub fn move_up_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_up_vim);
    }
    pub const move_up_vim_meta: Meta = .{ .description = "Move cursor up (vim)", .arguments = &.{.integer} };

    pub fn move_down_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_down_vim);
    }
    pub const move_down_vim_meta: Meta = .{ .description = "Move cursor down (vim)", .arguments = &.{.integer} };

    pub fn move_scroll_half_page_up_vim(_: *void, ctx: Ctx) Result {
        try move_scroll_half_page(ctx, .up);
    }
    pub const move_scroll_half_page_up_vim_meta: Meta = .{ .description = "Move and scroll half a page up (vim)" };

    pub fn move_scroll_half_page_down_vim(_: *void, ctx: Ctx) Result {
        try move_scroll_half_page(ctx, .down);
    }
    pub const move_scroll_half_page_down_vim_meta: Meta = .{ .description = "Move and scroll half a page down (vim)" };

    pub fn visual_scroll_half_page_up(_: *void, ctx: Ctx) Result {
        try visual_scroll(ctx, visual_cursor_half_page_up);
    }
    pub const visual_scroll_half_page_up_meta: Meta = .{ .description = "Extend selection and scroll half a page up (vim visual)" };

    pub fn visual_scroll_half_page_down(_: *void, ctx: Ctx) Result {
        try visual_scroll(ctx, visual_cursor_half_page_down);
    }
    pub const visual_scroll_half_page_down_meta: Meta = .{ .description = "Extend selection and scroll half a page down (vim visual)" };

    pub fn visual_scroll_page_up(_: *void, ctx: Ctx) Result {
        try visual_scroll(ctx, visual_cursor_page_up);
    }
    pub const visual_scroll_page_up_meta: Meta = .{ .description = "Extend selection and scroll a page up (vim visual)" };

    pub fn visual_scroll_page_down(_: *void, ctx: Ctx) Result {
        try visual_scroll(ctx, visual_cursor_page_down);
    }
    pub const visual_scroll_page_down_meta: Meta = .{ .description = "Extend selection and scroll a page down (vim visual)" };

    pub fn goto_line_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        const root = ed.buf_root() catch return;
        move_cursor_to_count_line(root, &ed.get_primary().cursor, ctx, .first, ed.metrics);
        ed.clamp(ctx.now);
        try ed.send_editor_jump_destination();
    }
    pub const goto_line_vim_meta: Meta = .{ .description = "Go to line (vim)", .arguments = &.{.integer} };

    pub fn move_end_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_last_char_vim);
    }
    pub const move_end_vim_meta: Meta = .{ .description = "Move cursor to the last character of the line (vim)" };

    pub fn cut_forward_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        const root_ = try ed.buf_root();
        const any_chars = for (ed.cursels.items) |cursel_| {
            if (cursel_) |cursel| if (cursel.cursor.col < root_.line_width(cursel.cursor.row, ed.metrics) catch 0) break true;
        } else false;
        if (!any_chars) return;
        const b = try ed.buf_for_update();
        var root = b.root;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.selection = null;
            const line_width = root.line_width(cursel.cursor.row, ed.metrics) catch 0;
            if (cursel.cursor.col >= line_width) continue;
            var end = cursel.cursor;
            for (0..@max(count, 1)) |_| {
                if (end.col >= line_width) break;
                end.move_right(root, ed.metrics) catch break;
            }
            cursel.selection = .{ .begin = cursel.cursor, .end = end };
            const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
            clipboard.add_chunk(cut_text);
        };
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            move_cursor_off_eol(root, &cursel.cursor, ed.metrics);
            cursel.cursor.target = cursel.cursor.col;
        };
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const cut_forward_vim_meta: Meta = .{ .description = "Cut [count] characters under the cursor, not past the line end (vim)", .arguments = &.{.integer} };

    pub fn change_forward_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, char_right_range, .change);
    }
    pub const change_forward_vim_meta: Meta = .{ .description = "Cut [count] characters under the cursor for a change, not past the line end (vim)", .arguments = &.{.integer} };

    pub fn cut_backward_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        const any_chars = for (ed.cursels.items) |cursel_| {
            if (cursel_) |cursel| if (cursel.cursor.col > 0) break true;
        } else false;
        if (!any_chars) return;
        const b = try ed.buf_for_update();
        var root = b.root;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.selection = null;
            if (cursel.cursor.col == 0) continue;
            var begin = cursel.cursor;
            for (0..@max(count, 1)) |_| {
                if (begin.col == 0) break;
                begin.move_left(root, ed.metrics) catch break;
            }
            cursel.selection = .{ .begin = begin, .end = cursel.cursor };
            const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
            clipboard.add_chunk(cut_text);
        };
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.cursor.target = cursel.cursor.col;
        };
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const cut_backward_vim_meta: Meta = .{ .description = "Cut [count] characters before the cursor, not past the line start (vim)", .arguments = &.{.integer} };

    pub fn move_buffer_end_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        ed.cancel_all_selections();
        const root = ed.buf_root() catch return;
        move_cursor_to_count_line(root, &ed.get_primary().cursor, ctx, .last, ed.metrics);
        ed.clamp(ctx.now);
        try ed.send_editor_jump_destination();
    }
    pub const move_buffer_end_vim_meta: Meta = .{ .description = "Go to the last line, or to line [count] (vim)", .arguments = &.{.integer} };

    pub fn cut_buffer_begin_vim(_: *void, ctx: Ctx) Result {
        try lines_to_count_line(ctx, .first, .cut);
    }
    pub const cut_buffer_begin_vim_meta: Meta = .{ .description = "Cut the lines up to the first line, or to line [count] (vim)", .arguments = &.{.integer} };

    pub fn cut_buffer_end_vim(_: *void, ctx: Ctx) Result {
        try lines_to_count_line(ctx, .last, .cut);
    }
    pub const cut_buffer_end_vim_meta: Meta = .{ .description = "Cut the lines down to the last line, or to line [count] (vim)", .arguments = &.{.integer} };

    pub fn copy_buffer_begin_vim(_: *void, ctx: Ctx) Result {
        try lines_to_count_line(ctx, .first, .copy);
    }
    pub const copy_buffer_begin_vim_meta: Meta = .{ .description = "Copy the lines up to the first line, or to line [count] (vim)", .arguments = &.{.integer} };

    pub fn copy_buffer_end_vim(_: *void, ctx: Ctx) Result {
        try lines_to_count_line(ctx, .last, .copy);
    }
    pub const copy_buffer_end_vim_meta: Meta = .{ .description = "Copy the lines down to the last line, or to line [count] (vim)", .arguments = &.{.integer} };

    pub fn move_word_left_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_word_left_vim);
    }
    pub const move_word_left_vim_meta: Meta = .{ .description = "Move cursor left by word (vim)", .arguments = &.{.integer} };

    pub fn move_word_right_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_word_right_vim);
    }
    pub const move_word_right_vim_meta: Meta = .{ .description = "Move cursor right by word (vim)", .arguments = &.{.integer} };

    pub fn move_word_right_end_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_word_right_end_vim);
    }
    pub const move_word_right_end_vim_meta: Meta = .{ .description = "Move cursor right by end of word (vim)", .arguments = &.{.integer} };

    pub fn move_long_word_left_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_long_word_left_vim);
    }
    pub const move_long_word_left_vim_meta: Meta = .{ .description = "Move cursor left by WORD (vim)", .arguments = &.{.integer} };

    pub fn move_long_word_right_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_long_word_right_vim);
    }
    pub const move_long_word_right_vim_meta: Meta = .{ .description = "Move cursor right by WORD (vim)", .arguments = &.{.integer} };

    pub fn move_long_word_right_end_vim(_: *void, ctx: Ctx) Result {
        try move_cursors(ctx, move_cursor_long_word_right_end_vim);
    }
    pub const move_long_word_right_end_vim_meta: Meta = .{ .description = "Move cursor right by end of WORD (vim)", .arguments = &.{.integer} };

    pub fn pause_undo_history_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (!ed.pause_undo) try ed.pause_undo_history(ctx);
    }
    pub const pause_undo_history_vim_meta: Meta = .{ .description = "Pause undo history unless it is paused already (vim)" };

    pub fn cut_word_left_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, word_left_range, .cut);
    }
    pub const cut_word_left_vim_meta: Meta = .{ .description = "Cut previous word to internal clipboard (vim)", .arguments = &.{.integer} };

    pub fn cut_word_right_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, word_right_range, .cut);
    }
    pub const cut_word_right_vim_meta: Meta = .{ .description = "Cut next word to internal clipboard (vim)", .arguments = &.{.integer} };

    pub fn cut_to_end_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, cut_to_end_range, .cut);
    }
    pub const cut_to_end_vim_meta: Meta = .{ .description = "Cut to end of line (vim)", .arguments = &.{.integer} };

    pub fn change_word_left_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, change_word_left_range, .change);
    }
    pub const change_word_left_vim_meta: Meta = .{ .description = "Cut previous word to internal clipboard for a change (vim)", .arguments = &.{.integer} };

    pub fn change_word_right_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, change_word_range, .change);
    }
    pub const change_word_right_vim_meta: Meta = .{ .description = "Cut to the end of the word to internal clipboard for a change (vim)", .arguments = &.{.integer} };

    pub fn change_to_end_vim(_: *void, ctx: Ctx) Result {
        try cut_count_range(ctx, change_to_end_range, .change);
    }
    pub const change_to_end_vim_meta: Meta = .{ .description = "Cut to end of line to internal clipboard for a change (vim)", .arguments = &.{.integer} };

    pub fn select_line_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        start_visual_area(ed);
        ed.selection_mode = .line;
        if (try visual_block_to_primary(ed)) |range| {
            visual_line_set_range(root, ed.get_primary(), range.anchor, range.head, ed.metrics);
            ed.clamp(ctx.now);
            return;
        }
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const range = if (cursel.selection != null and !is_visual_line(cursel))
                visual_range_of(root, cursel, ed.metrics)
            else
                VisualRange{ .anchor = cursel.cursor, .head = cursel.cursor };
            visual_line_set_range(root, cursel, range.anchor, range.head, ed.metrics);
        };
        ed.collapse_cursors();
        ed.clamp(ctx.now);
    }
    pub const select_line_vim_meta: Meta = .{ .description = "Select the line around the cursor (vim)" };

    pub fn visual_enable_selection(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;
        start_visual_area(ed);
        if (try visual_block_to_primary(ed)) |range|
            return visual_set_range(root, ed.get_primary(), range.anchor, range.head, ed.metrics);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const range = if (is_visual_line(cursel)) visual_line_range_of(cursel) else visual_range_of(root, cursel, ed.metrics);
            cursel.meta = .empty;
            visual_set_range(root, cursel, range.anchor, range.head, ed.metrics);
        };
    }
    pub const visual_enable_selection_meta: Meta = .{ .description = "Select the character under the cursor (vim visual)" };

    pub fn visual_block_enable(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;
        start_visual_area(ed);
        const primary = ed.get_primary();
        const range = if (is_visual_line(primary)) visual_line_range_of(primary) else visual_range_of(root, primary, ed.metrics);
        try visual_block_set(ed, root, range.anchor, range.head);
        ed.clamp(ctx.now);
    }
    pub const visual_block_enable_meta: Meta = .{ .description = "Select a block from the selection (vim visual block)" };

    pub fn clear_cursels_meta_vim(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        ed.clear_all_cursels_meta();
    }
    pub const clear_cursels_meta_vim_meta: Meta = .{ .description = "Clear the visual mode state of all cursors (vim)" };

    pub fn visual_swap_ends(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        if (visual_block_range(ed)) |range| {
            try visual_block_set(ed, root, range.head, range.anchor);
            return ed.clamp(ctx.now);
        }
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (is_visual_line(cursel)) {
                const range = visual_line_range_of(cursel);
                visual_line_set_range(root, cursel, range.head, range.anchor, ed.metrics);
            } else {
                const range = visual_range_of(root, cursel, ed.metrics);
                visual_set_range(root, cursel, range.head, range.anchor, ed.metrics);
            }
        };
        ed.clamp(ctx.now);
    }
    pub const visual_swap_ends_meta: Meta = .{ .description = "Swap the anchor and the head of the selection (vim visual)" };

    pub fn visual_block_swap_columns(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const range = visual_block_range(ed) orelse return;
        const cols = visual_block_columns(root, range, ed.metrics);
        const head_col = if (cols.eol) root.line_width(range.head.row, ed.metrics) catch 0 else range.head.col;
        try visual_block_set(ed, root, .{ .row = range.anchor.row, .col = head_col, .target = head_col }, .{ .row = range.head.row, .col = range.anchor.col, .target = range.anchor.col });
        ed.clamp(ctx.now);
    }
    pub const visual_block_swap_columns_meta: Meta = .{ .description = "Swap the columns of the anchor and the head (vim visual block)" };

    pub fn visual_block_insert(_: *void, ctx: Ctx) Result {
        try visual_block_insert_at(ctx, .left);
    }
    pub const visual_block_insert_meta: Meta = .{ .description = "Insert before the block on every row (vim visual block)" };

    pub fn visual_block_append(_: *void, ctx: Ctx) Result {
        try visual_block_insert_at(ctx, .right);
    }
    pub const visual_block_append_meta: Meta = .{ .description = "Append after the block on every row (vim visual block)" };

    pub fn visual_block_cut(_: *void, ctx: Ctx) Result {
        try visual_block_cut_op(ctx, .cut, .block);
    }
    pub const visual_block_cut_meta: Meta = .{ .description = "Cut the block (vim visual block)" };

    pub fn visual_block_cut_to_end(_: *void, ctx: Ctx) Result {
        try visual_block_cut_op(ctx, .cut, .to_end);
    }
    pub const visual_block_cut_to_end_meta: Meta = .{ .description = "Cut from the block to the line ends (vim visual block)" };

    pub fn visual_block_change(_: *void, ctx: Ctx) Result {
        try visual_block_cut_op(ctx, .change, .block);
    }
    pub const visual_block_change_meta: Meta = .{ .description = "Cut the block for a change (vim visual block)" };

    pub fn visual_block_change_to_end(_: *void, ctx: Ctx) Result {
        try visual_block_cut_op(ctx, .change, .to_end);
    }
    pub const visual_block_change_to_end_meta: Meta = .{ .description = "Cut from the block to the line ends for a change (vim visual block)" };

    pub fn join_lines_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const count = take_count();
        var root = try ed.buf_root();
        const last = last_line_vim(root, ed.metrics);
        if (visual_block_range(ed)) |range| {
            var primary = ed.get_primary().*;
            primary.meta = .empty;
            primary.selection = null;
            primary.cursor = .{ .row = @min(range.anchor.row, range.head.row) };
            ed.cursels.clearRetainingCapacity();
            (try ed.cursels.addOne(ed.allocator)).* = primary;
            state().join_rows.clearRetainingCapacity();
            try state().join_rows.append(SessionContext.current().allocator, @max(range.anchor.row, range.head.row) -| primary.cursor.row);
        } else {
            state().join_rows.clearRetainingCapacity();
            for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                var joins = (count orelse 2) -| 1;
                if (cursel.selection != null) {
                    const range = if (is_visual_line(cursel)) visual_line_range_of(cursel) else visual_range_of(root, cursel, ed.metrics);
                    const top = @min(range.anchor.row, range.head.row);
                    joins = @max(range.anchor.row, range.head.row) - top;
                    cursel.cursor = .{ .row = top };
                    cursel.selection = null;
                    cursel.meta = .empty;
                }
                try state().join_rows.append(SessionContext.current().allocator, joins);
            };
        }
        const b = try ed.buf_for_update();
        root = b.root;
        var idx: usize = 0;
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            defer idx += 1;
            const joins = @min(@max(state().join_rows.items[idx], 1), last -| cursel.cursor.row);
            root = try join_lines(ed, root, cursel, joins, b.allocator);
        };
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const join_lines_vim_meta: Meta = .{ .description = "Join lines (vim)" };

    pub fn visual_cancel(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.cancel(ctx);
        const root = ed.buf_root() catch return;
        ed.clear_all_cursels_meta();
        move_cursor_off_eol(root, &ed.get_primary().cursor, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const visual_cancel_meta: Meta = .{ .description = "Cancel the selection (vim visual)" };

    pub fn visual_copy(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;
        try copy_selections(ed);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection != null) {
            const range = visual_range_of(root, cursel, ed.metrics);
            collapse_to(cursel, if (range.anchor.right_of(range.head)) range.head else range.anchor);
        };
        ed.clamp(ctx.now);
    }
    pub const visual_copy_meta: Meta = .{ .description = "Copy selection and move to its start (vim visual)" };

    pub fn visual_copy_lines(_: *void, ctx: Ctx) Result {
        try copy_lines_and_collapse(ctx, .visual);
    }
    pub const visual_copy_lines_meta: Meta = .{ .description = "Copy selected lines and move to their start (vim visual)" };

    pub fn visual_line_copy(_: *void, ctx: Ctx) Result {
        try copy_lines_and_collapse(ctx, .visual_line);
    }
    pub const visual_line_copy_meta: Meta = .{ .description = "Copy selected lines and move to their start (vim visual line)" };

    pub fn visual_block_copy(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;
        const range = visual_block_range(ed) orelse return;
        visual_block_sort(ed);
        try copy_selections(ed);
        try tag_blockwise(ed, root, range);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.selection = null;
        };
        const primary = ed.get_primary();
        collapse_to(primary, visual_block_top_left(root, range, ed.metrics));
        move_cursor_off_eol(root, &primary.cursor, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const visual_block_copy_meta: Meta = .{ .description = "Copy selection and move to its top left corner (vim visual block)" };

    pub fn visual_left(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, move_cursor_left_vim);
    }
    pub const visual_left_meta: Meta = .{ .description = "Extend selection left (vim visual)", .arguments = &.{.integer} };

    pub fn visual_right(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_right);
    }
    pub const visual_right_meta: Meta = .{ .description = "Extend selection right (vim visual)", .arguments = &.{.integer} };

    pub fn visual_up(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, move_cursor_up_visual);
    }
    pub const visual_up_meta: Meta = .{ .description = "Extend selection up (vim visual)", .arguments = &.{.integer} };

    pub fn visual_down(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, move_cursor_down_visual);
    }
    pub const visual_down_meta: Meta = .{ .description = "Extend selection down (vim visual)", .arguments = &.{.integer} };

    pub fn visual_word_right(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_word_right);
    }
    pub const visual_word_right_meta: Meta = .{ .description = "Extend selection right by word (vim visual)", .arguments = &.{.integer} };

    pub fn visual_word_right_end(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_word_right_end);
    }
    pub const visual_word_right_end_meta: Meta = .{ .description = "Extend selection right to end of word (vim visual)", .arguments = &.{.integer} };

    pub fn visual_word_left(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_word_left);
    }
    pub const visual_word_left_meta: Meta = .{ .description = "Extend selection left by word (vim visual)", .arguments = &.{.integer} };

    pub fn visual_long_word_right(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_long_word_right);
    }
    pub const visual_long_word_right_meta: Meta = .{ .description = "Extend selection right by WORD (vim visual)", .arguments = &.{.integer} };

    pub fn visual_long_word_right_end(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_long_word_right_end);
    }
    pub const visual_long_word_right_end_meta: Meta = .{ .description = "Extend selection right to end of WORD (vim visual)", .arguments = &.{.integer} };

    pub fn visual_long_word_left(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, visual_cursor_long_word_left);
    }
    pub const visual_long_word_left_meta: Meta = .{ .description = "Extend selection left by WORD (vim visual)", .arguments = &.{.integer} };

    pub fn visual_begin_or_add_integer_argument_zero(_: *void, ctx: Ctx) Result {
        return if (@import("keybind").current_integer_argument()) |_|
            command.executeName("add_integer_argument_digit", .fmt(.{0}))
        else
            visual_move(ctx, Editor.move_cursor_begin);
    }
    pub const visual_begin_or_add_integer_argument_zero_meta: Meta = .{ .description = "Extend selection to beginning of line (vim visual)" };

    pub fn visual_first_non_blank(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, move_cursor_first_non_blank_op);
    }
    pub const visual_first_non_blank_meta: Meta = .{ .description = "Extend selection to first non-blank character (vim visual)" };

    pub fn visual_end(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, Editor.move_cursor_end);
    }
    pub const visual_end_meta: Meta = .{ .description = "Extend selection to end of line (vim visual)" };

    pub fn visual_buffer_begin(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        try visual_move_arg(ctx, move_cursor_to_first_or_count_line);
        try ed.send_editor_jump_destination();
    }
    pub const visual_buffer_begin_meta: Meta = .{ .description = "Extend selection to first line (vim visual)", .arguments = &.{.integer} };

    pub fn visual_buffer_end(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        try visual_move_arg(ctx, move_cursor_to_last_or_count_line);
        try ed.send_editor_jump_destination();
    }
    pub const visual_buffer_end_meta: Meta = .{ .description = "Extend selection to end of buffer (vim visual)", .arguments = &.{.integer} };

    pub fn visual_par_begin(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, Editor.move_cursor_to_prev_empty_line);
    }
    pub const visual_par_begin_meta: Meta = .{ .description = "Extend selection to beginning of paragraph (vim visual)", .arguments = &.{.integer} };

    pub fn visual_par_end(_: *void, ctx: Ctx) Result {
        try visual_move(ctx, Editor.move_cursor_to_next_empty_line);
    }
    pub const visual_par_end_meta: Meta = .{ .description = "Extend selection to end of paragraph (vim visual)", .arguments = &.{.integer} };

    pub fn visual_to_char_left(_: *void, ctx: Ctx) Result {
        try visual_move_arg(ctx, Editor.move_cursor_to_char_left);
    }
    pub const visual_to_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn visual_till_char_left(_: *void, ctx: Ctx) Result {
        try visual_move_arg(ctx, Editor.move_cursor_till_char_left);
    }
    pub const visual_till_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn visual_to_char_right(_: *void, ctx: Ctx) Result {
        try visual_move_arg(ctx, Editor.move_cursor_to_char_right);
    }
    pub const visual_to_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn visual_till_char_right(_: *void, ctx: Ctx) Result {
        try visual_move_arg(ctx, Editor.move_cursor_till_char_right);
    }
    pub const visual_till_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn copy_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try select_lines_count(ed, root, ctx);
        try copy_selections(ed);
        try tag_linewise();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.selection = null;
        };
        ed.clamp(ctx.now);
    }
    pub const copy_lines_internal_vim_meta: Meta = .{ .description = "Copy [count] lines to internal clipboard, and keep the cursors (vim)", .arguments = &.{.integer} };

    pub fn cut_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try select_lines_count(ed, root, ctx);
        try cut_selections(ed, ctx);
        try tag_linewise();
        const root_ = ed.buf_root() catch return;
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.cursor.row = @min(cursel.cursor.row, last_line_vim(root_, ed.metrics));
            move_cursor_first_non_blank(root_, &cursel.cursor, ed.metrics);
            cursel.cursor.target = cursel.cursor.col;
        };
        ed.clamp(ctx.now);
    }
    pub const cut_lines_internal_vim_meta: Meta = .{ .description = "Cut selected lines to internal clipboard (vim)", .arguments = &.{.integer} };

    pub fn change_lines_internal_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const pause = !ed.pause_undo;
        if (pause) try ed.pause_undo_history(ctx);
        errdefer if (pause) ed.resume_undo_history(ctx) catch {};
        const b = try ed.buf_for_update();
        var root = b.root;
        try select_lines_count(ed, root, ctx);

        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection == null) continue;
            root = try change_lines_of(ed, root, cursel, clipboard.allocator, b.allocator);
        };
        try tag_linewise();

        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const change_lines_internal_vim_meta: Meta = .{ .description = "Cut selected lines to internal clipboard and keep an empty line (vim)", .arguments = &.{.integer} };

    pub fn visual_cut_lines(_: *void, ctx: Ctx) Result {
        try visual_selection_to_lines();
        try cut_lines_internal_vim(undefined, ctx);
    }
    pub const visual_cut_lines_meta: Meta = .{ .description = "Cut the lines of the selection (vim visual)" };

    pub fn visual_change_lines(_: *void, ctx: Ctx) Result {
        try visual_selection_to_lines();
        try change_lines_internal_vim(undefined, ctx);
    }
    pub const visual_change_lines_meta: Meta = .{ .description = "Change the lines of the selection (vim visual)" };

    pub fn paste_internal_vim_after(_: *void, ctx: Ctx) Result {
        try paste_vim(ctx, .after);
    }
    pub const paste_internal_vim_after_meta: Meta = .{ .description = "Paste from internal clipboard, yanked lines below the current line (vim)", .arguments = &.{.integer} };

    pub fn paste_internal_vim_before(_: *void, ctx: Ctx) Result {
        try paste_vim(ctx, .before);
    }
    pub const paste_internal_vim_before_meta: Meta = .{ .description = "Paste from internal clipboard, yanked lines above the current line (vim)", .arguments = &.{.integer} };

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
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_word_meta: Meta = .{ .description = "Select inside word" };

    pub fn select_around_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_word_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_word_meta: Meta = .{ .description = "Select around word" };

    pub fn select_inside_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_parentheses_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_parentheses_meta: Meta = .{ .description = "Select inside ()" };

    pub fn select_around_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_parentheses_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_parentheses_meta: Meta = .{ .description = "Select around ()" };

    pub fn select_inside_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_square_brackets_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_square_brackets_meta: Meta = .{ .description = "Select inside []" };

    pub fn select_around_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_square_brackets_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_square_brackets_meta: Meta = .{ .description = "Select around []" };

    pub fn select_inside_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_angle_brackets_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_angle_brackets_meta: Meta = .{ .description = "Select inside <>" };

    pub fn select_around_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_angle_brackets_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_angle_brackets_meta: Meta = .{ .description = "Select around <>" };

    pub fn select_inside_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_braces_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_braces_meta: Meta = .{ .description = "Select inside {}" };

    pub fn select_around_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_braces_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_braces_meta: Meta = .{ .description = "Select around {}" };

    pub fn select_inside_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_single_quotes_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_single_quotes_meta: Meta = .{ .description = "Select inside ''" };

    pub fn select_around_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_single_quotes_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_single_quotes_meta: Meta = .{ .description = "Select around ''" };

    pub fn select_inside_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_double_quotes_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_double_quotes_meta: Meta = .{ .description = "Select inside \"\"" };

    pub fn select_around_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_double_quotes_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_around_double_quotes_meta: Meta = .{ .description = "Select around \"\"" };

    pub fn select_inside_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_backticks_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
    }
    pub const select_inside_backticks_meta: Meta = .{ .description = "Select inside ``" };

    pub fn select_around_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_backticks_textobject, ed.metrics);
        visual_cursor_to_head(ed, root);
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
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_word_meta: Meta = .{ .description = "Copy inside word" };

    pub fn copy_around_word(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_word_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_word_meta: Meta = .{ .description = "Copy around word" };

    pub fn copy_inside_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_parentheses_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_parentheses_meta: Meta = .{ .description = "Copy inside ()" };

    pub fn copy_around_parentheses(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_parentheses_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_parentheses_meta: Meta = .{ .description = "Copy around ()" };

    pub fn copy_inside_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_square_brackets_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_square_brackets_meta: Meta = .{ .description = "Copy inside []" };

    pub fn copy_around_square_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_square_brackets_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_square_brackets_meta: Meta = .{ .description = "Copy around []" };

    pub fn copy_inside_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_angle_brackets_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_angle_brackets_meta: Meta = .{ .description = "Copy inside <>" };

    pub fn copy_around_angle_brackets(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_angle_brackets_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_angle_brackets_meta: Meta = .{ .description = "Copy around <>" };

    pub fn copy_inside_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_braces_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_braces_meta: Meta = .{ .description = "Copy inside {}" };

    pub fn copy_around_braces(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_braces_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_braces_meta: Meta = .{ .description = "Copy around {}" };

    pub fn copy_inside_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_single_quotes_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_single_quotes_meta: Meta = .{ .description = "Copy inside ''" };

    pub fn copy_around_single_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_single_quotes_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_single_quotes_meta: Meta = .{ .description = "Copy around ''" };

    pub fn copy_inside_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_double_quotes_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_double_quotes_meta: Meta = .{ .description = "Copy inside \"\"" };

    pub fn copy_around_double_quotes(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_double_quotes_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_double_quotes_meta: Meta = .{ .description = "Copy around \"\"" };

    pub fn copy_inside_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_inside_backticks_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_inside_backticks_meta: Meta = .{ .description = "Copy inside ``" };

    pub fn copy_around_backticks(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        try ed.with_cursels_const(root, select_around_backticks_textobject, ed.metrics);
        try copy_selections_to_start(ed);
    }
    pub const copy_around_backticks_meta: Meta = .{ .description = "Copy around ``" };

    pub fn operator_count_vim(_: *void, ctx: Ctx) Result {
        var mode: []const u8 = undefined;
        var digit: usize = 0;
        if (!try ctx.args.match(.{ tp.extract(&mode), tp.extract(&digit) }))
            return error.InvalidOperatorCountArgument;
        state().operator_count = .{ .before = take_count() orelse 1, .after = digit };
        try cmd("enter_mode", command.fmt(.{mode}));
    }
    pub const operator_count_vim_meta: Meta = .{ .description = "Start a count after an operator (vim)", .arguments = &.{ .string, .integer } };

    pub fn operator_count_digit_vim(_: *void, ctx: Ctx) Result {
        var digit: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&digit)})) return error.InvalidOperatorCountArgument;
        state().operator_count.after = state().operator_count.after *| 10 +| digit;
    }
    pub const operator_count_digit_vim_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn operator_count_apply_vim(_: *void, _: Ctx) Result {
        @import("keybind").set_integer_argument(state().operator_count.before *| state().operator_count.after);
        state().operator_count = .{};
    }
    pub const operator_count_apply_vim_meta: Meta = .{};

    pub fn operator_vim(_: *void, ctx: Ctx) Result {
        var op_name: []const u8 = undefined;
        var motion_name: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&op_name), tp.extract(&motion_name) }))
            return error.InvalidOperatorArgument;
        const op = std.meta.stringToEnum(RangeOp, op_name) orelse return error.InvalidOperatorArgument;
        const motion = std.meta.stringToEnum(Motion, motion_name) orelse return error.InvalidOperatorArgument;
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const count = take_count();
        if (try range_op(ed, ctx, op, MotionRange{ .motion = motion, .op = op, .count = count }))
            if (op == .change) try cmd("enter_mode", command.fmt(.{"insert"}));
    }
    pub const operator_vim_meta: Meta = .{ .description = "Cut, change or copy to a motion (vim)", .arguments = &.{ .string, .string } };

    pub fn char_motion_vim(_: *void, ctx: Ctx) Result {
        var motion_name: []const u8 = undefined;
        var op_name: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&motion_name), tp.extract(&op_name) }))
            return error.InvalidCharMotionArgument;
        const motion = std.meta.stringToEnum(CharMotion, motion_name) orelse return error.InvalidCharMotionArgument;
        const op = std.meta.stringToEnum(CharMotionOp, op_name) orelse return error.InvalidCharMotionArgument;
        state().pending_char_motion = .{ .motion = motion, .op = op, .count = take_count() orelse 1 };
        try cmd("move_to_char", command.fmt(.{switch (motion) {
            .f, .t => "char_motion_right_vim",
            .F, .T => "char_motion_left_vim",
        }}));
    }
    pub const char_motion_vim_meta: Meta = .{ .description = "Move, extend, cut, change or copy to a character (vim)", .arguments = &.{ .string, .string } };

    pub fn char_motion_right_vim(_: *void, ctx: Ctx) Result {
        try char_motion_pending(ctx);
    }
    pub const char_motion_right_vim_meta: Meta = .{ .arguments = &.{.string} };

    pub fn char_motion_left_vim(_: *void, ctx: Ctx) Result {
        try char_motion_pending(ctx);
    }
    pub const char_motion_left_vim_meta: Meta = .{ .arguments = &.{.string} };

    pub fn repeat_char_motion_vim(_: *void, ctx: Ctx) Result {
        try repeat_char_motion(ctx, .same);
    }
    pub const repeat_char_motion_vim_meta: Meta = .{ .description = "Repeat the last f, t, F or T (vim)", .arguments = &.{.string} };

    pub fn repeat_char_motion_reverse_vim(_: *void, ctx: Ctx) Result {
        try repeat_char_motion(ctx, .reverse);
    }
    pub const repeat_char_motion_reverse_vim_meta: Meta = .{ .description = "Repeat the last f, t, F or T in the other direction (vim)", .arguments = &.{.string} };

    pub fn visual_reselect_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const stored = visual_areas_of(ed) orelse return;
        const areas = stored.*;
        if (current_visual_area(ed) == null) return select_visual_area(ed, ctx, areas.live orelse return);
        try select_visual_area(ed, ctx, areas.previous orelse return);
        stored.previous = areas.live;
    }
    pub const visual_reselect_vim_meta: Meta = .{ .description = "Select the previous visual area again (vim)" };

    pub fn mouse_click_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const click = try mouse_args(ctx);
        const visual = ed.get_primary().selection != null;
        state().mouse_drag_unit = .char;
        try ed.primary_click(click.y, click.x, .{ .alt_click = click.alt_click, .jump = click.jump });
        if (visual) try cmd("enter_mode", command.fmt(.{"normal"}));
        const root = try ed.buf_root();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            move_cursor_off_eol(root, &cursel.cursor, ed.metrics);
            cursel.cursor.target = cursel.cursor.col;
        };
    }
    pub const mouse_click_vim_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_double_click_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const click = try mouse_args(ctx);
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, click) orelse return;
        state().mouse_word = word_bounds_vim(root, pos, ed.metrics);
        state().mouse_drag_unit = .word;
        try enter_visual_for_mouse(ed, "visual", pos);
        visual_set_range(root, ed.get_primary(), state().mouse_word.anchor, state().mouse_word.head, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_double_click_vim_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_triple_click_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const click = try mouse_args(ctx);
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, click) orelse return;
        state().mouse_line_row = pos.row;
        state().mouse_drag_unit = .line;
        try enter_visual_for_mouse(ed, "visual line", pos);
        ed.selection_mode = .line;
        visual_line_set_range(root, ed.get_primary(), pos, pos, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_triple_click_vim_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_drag_vim(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const drag = try mouse_args(ctx);
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, .{ .y = @max(drag.y, 0), .x = @max(drag.x, 0) }) orelse return;
        switch (state().mouse_drag_unit) {
            .char => {
                const primary = ed.get_primary();
                const anchor = if (primary.selection == null) blk: {
                    const anchor = primary.cursor;
                    try cmd("enter_mode", command.fmt(.{"visual"}));
                    break :blk anchor;
                } else visual_range_of(root, primary, ed.metrics).anchor;
                visual_set_range(root, ed.get_primary(), anchor, pos, ed.metrics);
            },
            .word => {
                const word = word_bounds_vim(root, pos, ed.metrics);
                if (pos.right_of(state().mouse_word.anchor) or pos.eql(state().mouse_word.anchor))
                    visual_set_range(root, ed.get_primary(), state().mouse_word.anchor, if (word.head.right_of(state().mouse_word.head)) word.head else state().mouse_word.head, ed.metrics)
                else
                    visual_set_range(root, ed.get_primary(), state().mouse_word.head, word.anchor, ed.metrics);
            },
            .line => visual_line_set_range(root, ed.get_primary(), .{ .row = state().mouse_line_row }, pos, ed.metrics),
        }
        ed.clamp(ctx.now);
    }
    pub const mouse_drag_vim_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn inner_block_vim(_: *void, ctx: Ctx) Result {
        var op_name: []const u8 = undefined;
        var open: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&op_name), tp.extract(&open) }))
            return error.InvalidInnerBlockArgument;
        const op = std.meta.stringToEnum(RangeOp, op_name) orelse return error.InvalidInnerBlockArgument;
        const textobject: *const fn (Buffer.Root, *CurSel, Buffer.Metrics) anyerror!void = switch (if (open.len > 0) open[0] else 0) {
            '(' => select_inside_parentheses_textobject,
            '[' => select_inside_square_brackets_textobject,
            '<' => select_inside_angle_brackets_textobject,
            '{' => select_inside_braces_textobject,
            else => return error.InvalidInnerBlockArgument,
        };
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        _ = take_count();
        if (try range_op(ed, ctx, op, InnerBlockRange{ .textobject = textobject }))
            if (op == .change) try cmd("enter_mode", command.fmt(.{"insert"}));
    }
    pub const inner_block_vim_meta: Meta = .{ .description = "Cut, change or copy inside a bracket pair (vim)", .arguments = &.{ .string, .string } };

    pub fn replace_char_input_vim(_: *void, ctx: Ctx) Result {
        var mode_name: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&mode_name)})) return error.InvalidReplaceCharArgument;
        state().pending_replace = .{
            .mode = std.meta.stringToEnum(ReplaceMode, mode_name) orelse return error.InvalidReplaceCharArgument,
            .count = take_count() orelse 1,
        };
        try cmd("get_char_command", command.fmt(.{ "replace_char_vim", "🗘 replace" }));
    }
    pub const replace_char_input_vim_meta: Meta = .{ .description = "Replace characters with a character (vim)", .arguments = &.{.string} };

    pub fn replace_char_vim(_: *void, ctx: Ctx) Result {
        var egc_: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&egc_)})) return error.InvalidReplaceCharArgument;
        var buf: [16]u8 = undefined;
        const egc = buf[0..@min(egc_.len, buf.len)];
        @memcpy(egc, egc_[0..egc.len]);
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        switch (state().pending_replace.mode) {
            .normal => try replace_chars_vim(ed, ctx, egc, state().pending_replace.count),
            .visual => {
                try cmd("exit_mini_mode", .empty_from(ctx));
                try visual_replace_chars(ed, ctx, egc);
                try cmd("enter_mode", command.fmt(.{"normal"}));
            },
        }
    }
    pub const replace_char_vim_meta: Meta = .{ .arguments = &.{.string} };
};

const VisualMode = enum { char, line, block };
const VisualArea = struct { mode: VisualMode, anchor: Cursor, head: Cursor };

const VisualAreas = struct { key: u64 = 0, live: ?VisualArea = null, previous: ?VisualArea = null };

fn visual_area_key(ed: *const Editor) ?u64 {
    return std.hash.Wyhash.hash(0, ed.file_path orelse return null);
}

fn visual_areas_of(ed: *Editor) ?*VisualAreas {
    const key = visual_area_key(ed) orelse return null;
    var idx: usize = state().visual_areas.len - 1;
    for (state().visual_areas, 0..) |areas, i| if (areas.key == key) {
        idx = i;
        break;
    };
    const found = state().visual_areas[idx];
    std.mem.copyBackwards(VisualAreas, state().visual_areas[1 .. idx + 1], state().visual_areas[0..idx]);
    state().visual_areas[0] = if (found.key == key) found else .{ .key = key };
    return &state().visual_areas[0];
}

fn record_visual_area(mode: VisualMode, anchor: Cursor, head: Cursor) void {
    const ed = tui.get_active_editor() orelse return;
    const areas = visual_areas_of(ed) orelse return;
    areas.live = .{ .mode = mode, .anchor = anchor, .head = head };
}

fn start_visual_area(ed: *Editor) void {
    if (ed.get_primary().selection != null) return;
    const areas = visual_areas_of(ed) orelse return;
    if (areas.live) |live| areas.previous = live;
}

fn current_visual_area(ed: *Editor) ?VisualArea {
    if (visual_block_range(ed)) |range| return .{ .mode = .block, .anchor = range.anchor, .head = range.head };
    const primary = ed.get_primary();
    if (primary.selection == null) return null;
    if (is_visual_line(primary)) {
        const range = visual_line_range_of(primary);
        return .{ .mode = .line, .anchor = range.anchor, .head = range.head };
    }
    const root = ed.buf_root() catch return null;
    const range = visual_range_of(root, primary, ed.metrics);
    return .{ .mode = .char, .anchor = range.anchor, .head = range.head };
}

fn clamp_to_buffer(root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) Cursor {
    var c = cursor;
    c.row = @min(c.row, last_line_vim(root, metrics));
    const width = root.line_width(c.row, metrics) catch 0;
    if (c.target != visual_block_eol) c.target = @min(c.target, width);
    c.col = @min(c.col, width);
    return c;
}

fn select_visual_area(ed: *Editor, ctx: command.Context, area: VisualArea) command.Result {
    try cmd("enter_mode", command.fmt(.{switch (area.mode) {
        .char => "visual",
        .line => "visual line",
        .block => "visual block",
    }}));
    const root = try ed.buf_root();
    const anchor = clamp_to_buffer(root, area.anchor, ed.metrics);
    const head = clamp_to_buffer(root, area.head, ed.metrics);
    switch (area.mode) {
        .block => try visual_block_set(ed, root, anchor, head),
        .char, .line => {
            var primary = ed.get_primary().*;
            primary.meta = .empty;
            ed.cursels.clearRetainingCapacity();
            (try ed.cursels.addOne(ed.allocator)).* = primary;
            if (area.mode == .line) {
                ed.selection_mode = .line;
                visual_line_set_range(root, ed.get_primary(), anchor, head, ed.metrics);
            } else visual_set_range(root, ed.get_primary(), anchor, head, ed.metrics);
        },
    }
    ed.clamp(ctx.now);
}

const MouseArgs = struct { y: c_int, x: c_int, alt_click: bool = false, jump: bool = false };

fn mouse_args(ctx: command.Context) !MouseArgs {
    var args: MouseArgs = .{ .y = 0, .x = 0 };
    if (!try ctx.args.match(.{ tp.extract(&args.y), tp.extract(&args.x), tp.extract(&args.alt_click), tp.extract(&args.jump) }))
        return error.InvalidMouseArgument;
    return args;
}

fn mouse_pos(ed: *Editor, root: Buffer.Root, args: MouseArgs) ?Cursor {
    if (args.y < 0 or args.x < 0) return null;
    var pos: Cursor = .{};
    pos.move_abs(root, &ed.view, @intCast(args.y), @intCast(args.x), ed.metrics) catch return null;
    move_cursor_off_eol(root, &pos, ed.metrics);
    pos.target = pos.col;
    return pos;
}

fn word_bounds_vim(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) VisualRange {
    var cursel: CurSel = .{ .cursor = pos };
    select_word_textobject(root, &cursel, metrics, .inside) catch return .{ .anchor = pos, .head = pos };
    const sel = cursel.selection orelse return .{ .anchor = pos, .head = pos };
    var last = sel.end;
    if (!last.eql(sel.begin)) last.move_left(root, metrics) catch {};
    return .{ .anchor = sel.begin, .head = last };
}

fn enter_visual_for_mouse(ed: *Editor, mode: []const u8, pos: Cursor) command.Result {
    ed.cancel_all_selections();
    const primary = ed.get_primary();
    primary.selection = null;
    primary.cursor = pos;
    try cmd("enter_mode", command.fmt(.{mode}));
}

const ReplaceMode = enum { normal, visual };

fn replace_chars_vim(ed: *Editor, ctx: command.Context, egc: []const u8, count: usize) command.Result {
    const root_ = try ed.buf_root();
    const ok = for (ed.cursels.items) |*cursel_| {
        if (cursel_.*) |*cursel| if (replace_end(root_, cursel.cursor, count, ed.metrics)) |_| break true;
    } else false;
    if (!ok) return;
    const line_break = std.mem.eql(u8, egc, "\n");
    const text = if (line_break) try ed.allocator.dupe(u8, egc) else try repeat_text(ed.allocator, egc, count);
    defer ed.allocator.free(text);
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        cursel.selection = null;
        const end = replace_end(root, cursel.cursor, count, ed.metrics) orelse continue;
        const start = cursel.cursor;
        cursel.selection = .{ .begin = start, .end = end };
        root = try insert_line_vim(ed, root, cursel, text, b.allocator);
        cursel.selection = null;
        cursel.cursor = if (line_break) .{ .row = start.row + 1, .col = 0 } else start;
        if (!line_break) for (1..count) |_| cursel.cursor.move_right(root, ed.metrics) catch break;
        cursel.cursor.target = cursel.cursor.col;
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
}

fn replace_end(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?Cursor {
    const line_width = root.line_width(cursor.row, metrics) catch return null;
    var end = cursor;
    for (0..@max(count, 1)) |_| {
        if (end.col >= line_width) return null;
        end.move_right(root, metrics) catch return null;
    }
    return end;
}

fn repeat_text(allocator: Allocator, text: []const u8, count: usize) ![]u8 {
    const result = try allocator.alloc(u8, text.len * @max(count, 1));
    for (0..@max(count, 1)) |i| @memcpy(result[i * text.len ..][0..text.len], text);
    return result;
}

fn visual_replace_chars(ed: *Editor, ctx: command.Context, egc_: []const u8) command.Result {
    const egc = if (std.mem.eql(u8, egc_, "\n")) "\r" else egc_;
    const root_ = try ed.buf_root();
    const block_top_left = if (visual_block_range(ed)) |range| visual_block_top_left(root_, range, ed.metrics) else null;
    const b = try ed.buf_for_update();
    var root = b.root;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ed.allocator);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        var sel = cursel.selection orelse continue;
        sel.normalize();
        if (sel.empty()) {
            cursel.selection = null;
            continue;
        }
        text.clearRetainingCapacity();
        var pos = sel.begin;
        while (pos.row < sel.end.row or (pos.row == sel.end.row and pos.col < sel.end.col)) {
            const line_width = root.line_width(pos.row, ed.metrics) catch break;
            if (pos.col >= line_width) {
                try text.append(ed.allocator, '\n');
                pos = .{ .row = pos.row + 1, .col = 0 };
                continue;
            }
            try text.appendSlice(ed.allocator, egc);
            pos.move_right(root, ed.metrics) catch break;
        }
        cursel.selection = sel;
        root = try insert_line_vim(ed, root, cursel, text.items, b.allocator);
        collapse_to(cursel, sel.begin);
    };
    try ed.update_buf(root, ctx.now);
    if (block_top_left) |top_left| {
        ed.cancel_all_selections();
        collapse_to(ed.get_primary(), top_left);
    }
    ed.clamp(ctx.now);
}

fn take_count() ?usize {
    const keybind = @import("keybind");
    const count = keybind.current_integer_argument();
    keybind.clear_integer_argument();
    return count;
}

const CharMotion = enum { f, t, F, T };
const CharMotionOp = enum { move, visual, cut, change, copy };

const CharTarget = struct {
    motion: CharMotion,
    buf: [16]u8 = undefined,
    len: usize = 0,

    fn init(motion: CharMotion, text: []const u8) CharTarget {
        var self: CharTarget = .{ .motion = motion };
        self.len = @min(text.len, self.buf.len);
        @memcpy(self.buf[0..self.len], text[0..self.len]);
        return self;
    }

    fn egc(self: *const CharTarget) []const u8 {
        return self.buf[0..self.len];
    }

    fn reversed(self: CharTarget) CharTarget {
        var r = self;
        r.motion = switch (self.motion) {
            .f => .F,
            .t => .T,
            .F => .f,
            .T => .t,
        };
        return r;
    }
};

fn char_motion_pending(ctx: command.Context) command.Result {
    var egc: []const u8 = undefined;
    if (!try ctx.args.match(.{tp.extract(&egc)})) return error.InvalidCharMotionArgument;
    const target: CharTarget = .init(state().pending_char_motion.motion, egc);
    try cmd("exit_mini_mode", .empty_from(ctx));
    state().last_char_target = target;
    try run_char_motion(ctx, target, state().pending_char_motion.op, state().pending_char_motion.count, false);
}

fn repeat_char_motion(ctx: command.Context, direction: enum { same, reverse }) command.Result {
    var op_name: []const u8 = undefined;
    if (!try ctx.args.match(.{tp.extract(&op_name)})) return error.InvalidCharMotionArgument;
    const op = std.meta.stringToEnum(CharMotionOp, op_name) orelse return error.InvalidCharMotionArgument;
    const count = take_count() orelse 1;
    const last = state().last_char_target orelse return;
    try run_char_motion(ctx, if (direction == .reverse) last.reversed() else last, op, count, true);
}

fn run_char_motion(ctx: command.Context, target: CharTarget, op: CharMotionOp, count: usize, repeat: bool) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    state().char_find = .{ .target = target, .count = count, .repeat = repeat };
    switch (op) {
        .move => try move_cursors(.empty_from(ctx), char_find_move),
        .visual => try visual_move(.empty_from(ctx), char_find_move),
        .cut, .change, .copy => {
            const range_op_: RangeOp = switch (op) {
                .cut => .cut,
                .change => .change,
                else => .copy,
            };
            if (try range_op(ed, ctx, range_op_, CharRange{ .target = target, .count = count, .repeat = repeat }))
                if (op == .change) try cmd("enter_mode", command.fmt(.{"insert"}));
        },
    }
}

fn char_find_move(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    cursor.* = find_char_vim(root, cursor.*, state().char_find.target, state().char_find.count, state().char_find.repeat, metrics) orelse return error.Stop;
    cursor.target = cursor.col;
}

fn find_char_vim(root: Buffer.Root, cursor: Cursor, target: CharTarget, count: usize, repeat: bool, metrics: Buffer.Metrics) ?Cursor {
    const forward = target.motion == .f or target.motion == .t;
    const till = target.motion == .t or target.motion == .T;
    const line_width = root.line_width(cursor.row, metrics) catch return null;
    var pos = cursor;
    var found: usize = 0;
    var skip = repeat and till;
    while (true) {
        if (forward) {
            if (pos.col >= line_width) return null;
            pos.move_right(root, metrics) catch return null;
            if (pos.col >= line_width) return null;
        } else {
            if (pos.col == 0) return null;
            pos.move_left(root, metrics) catch return null;
        }
        if (skip) {
            skip = false;
            continue;
        }
        const egc, _, _ = root.egc_at(pos.row, pos.col, metrics) catch return null;
        if (!std.mem.eql(u8, egc, target.egc())) continue;
        found += 1;
        if (found < @max(count, 1)) continue;
        if (till) (if (forward) pos.move_left(root, metrics) else pos.move_right(root, metrics)) catch return null;
        return pos;
    }
}

const CharRange = struct {
    target: CharTarget,
    count: usize,
    repeat: bool,

    fn range(self: CharRange, root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) ?CutRange {
        const pos = find_char_vim(root, cursor, self.target, self.count, self.repeat, metrics) orelse return null;
        switch (self.target.motion) {
            .f, .t => {
                var end = pos;
                end.move_right(root, metrics) catch return null;
                return .{ .sel = .{ .begin = cursor, .end = end }, .start = cursor };
            },
            .F, .T => return .{ .sel = .{ .begin = pos, .end = cursor }, .start = pos },
        }
    }
};

const Motion = enum { h, l, j, k, w, W, e, E, b, B, @"0", @"^", @"$", G, gg, @"{", @"}" };

const MotionRange = struct {
    motion: Motion,
    op: RangeOp,
    count: ?usize,

    fn range(self: MotionRange, root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) ?CutRange {
        const count = @max(self.count orelse 1, 1);
        const exclusive_op: ChangeOp = if (self.op == .change) .change else .cut;
        switch (self.motion) {
            .h => {
                if (cursor.col == 0) return null;
                var begin = cursor;
                for (0..count) |_| {
                    if (begin.col == 0) break;
                    begin.move_left(root, metrics) catch break;
                }
                return .{ .sel = .{ .begin = begin, .end = cursor } };
            },
            .l => {
                const line_width = root.line_width(cursor.row, metrics) catch return null;
                if (cursor.col >= line_width) return null;
                return char_right_range(root, cursor, count, metrics);
            },
            .j => {
                const last = last_line_vim(root, metrics);
                if (cursor.row >= last) return null;
                return lines_range(root, cursor.row, @min(cursor.row + count, last), cursor, metrics);
            },
            .k => {
                if (cursor.row == 0) return null;
                var start = cursor;
                for (0..count) |_| start.move_up(root, metrics) catch break;
                move_cursor_off_eol(root, &start, metrics);
                return lines_range(root, start.row, cursor.row, start, metrics);
            },
            .w, .W => {
                const kind: WordKind = if (self.motion == .w) .word else .long_word;
                if (self.op == .change) return change_word_range_kind(root, cursor, count, kind, metrics);
                return word_right_range_kind(root, cursor, count, kind, exclusive_op, metrics);
            },
            .e, .E => {
                const kind: WordKind = if (self.motion == .e) .word else .long_word;
                var end = cursor;
                for (0..count) |_| end_word_vim(root, &end, kind, false, metrics) catch break;
                if (end.eql(cursor)) return null;
                end.move_right(root, metrics) catch {};
                return .{ .sel = .{ .begin = cursor, .end = end } };
            },
            .b, .B => {
                const kind: WordKind = if (self.motion == .b) .word else .long_word;
                var begin = cursor;
                for (0..count) |_| bck_word_vim(root, &begin, kind, metrics) catch break;
                if (begin.eql(cursor)) return null;
                return exclusive_range_vim(root, begin, cursor, exclusive_op, metrics);
            },
            .@"0" => {
                if (cursor.col == 0) return null;
                return .{ .sel = .{ .begin = .{ .row = cursor.row, .col = 0 }, .end = cursor } };
            },
            .@"^" => {
                var first = cursor;
                move_cursor_first_non_blank(root, &first, metrics);
                if (first.col == cursor.col) return null;
                return if (first.col < cursor.col)
                    .{ .sel = .{ .begin = first, .end = cursor } }
                else
                    .{ .sel = .{ .begin = cursor, .end = first }, .start = cursor };
            },
            .@"$" => return line_end_range(root, cursor, count, metrics, self.op == .cut),
            .G, .gg => {
                const last = last_line_vim(root, metrics);
                const row = if (self.count) |n| @min(@max(n, 1) - 1, last) else if (self.motion == .G) last else 0;
                var target: Cursor = .{ .row = row, .col = 0 };
                move_cursor_first_non_blank(root, &target, metrics);
                const start = if (target.right_of(cursor)) cursor else target;
                return lines_range(root, @min(row, cursor.row), @max(row, cursor.row), start, metrics);
            },
            .@"}", .@"{" => {
                var pos = cursor;
                for (0..count) |_| (if (self.motion == .@"}")
                    Editor.move_cursor_to_next_empty_line(root, &pos, metrics)
                else
                    Editor.move_cursor_to_prev_empty_line(root, &pos, metrics)) catch break;
                if (pos.eql(cursor)) return null;
                return if (self.motion == .@"}")
                    exclusive_range_vim(root, cursor, pos, exclusive_op, metrics)
                else
                    exclusive_range_vim(root, pos, cursor, exclusive_op, metrics);
            },
        }
    }
};

fn lines_range(root: Buffer.Root, first: usize, last: usize, start: Cursor, metrics: Buffer.Metrics) CutRange {
    var end: Cursor = .{ .row = last, .col = 0 };
    end.move_end(root, metrics);
    end.move_right(root, metrics) catch {};
    return .{ .sel = .{ .begin = .{ .row = first, .col = 0 }, .end = end }, .linewise = true, .start = start };
}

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
    var count: usize = 1;
    _ = ctx.args.match(.{tp.extract(&count)}) catch false;
    count = @max(count, 1);

    const b = try ed.buf_for_update();
    var root = b.root;

    var block_width: usize = 0;
    var block_eol = false;
    if (clipboard_entries[0].match_meta(.{ "vim", "blockwise", cbor.extract(&block_width), cbor.extract(&block_eol) })) {
        var i = ed.cursels.items.len;
        while (i > 0) {
            i -= 1;
            const cursel = &(ed.cursels.items[i] orelse continue);
            root = try paste_block(ed, root, cursel, clipboard_entries, .{ .width = block_width, .eol = block_eol }, count, placement, b.allocator);
        }
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
        return;
    }

    var bytes: usize = 0;
    var cursel_idx = ed.cursels.items.len - 1;
    var idx = clipboard_entries.len - 1;
    var before: ?struct { block_row: usize, line_row: usize } = null;
    while (true) {
        const cursel_ = &ed.cursels.items[cursel_idx];
        if (cursel_.*) |*cursel| {
            const entry = clipboard_entries[idx];
            const text = if (count > 1) try repeat_text(ed.allocator, entry.text, count) else entry.text;
            defer if (count > 1) ed.allocator.free(text);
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
                root = try insert_chars_vim(ed, root, cursel, text, b.allocator, placement);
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
            const begin = cursel.cursor;
            root = try replace_selection(ed, root, cursel, entry, cut_text, selection, b.allocator);
            if (cursel_idx == ed.cursels.items.len - 1) record_pasted_area(ed, root, begin, entry, selection);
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

fn record_pasted_area(ed: *Editor, root: Buffer.Root, begin: Cursor, entry: tui.Clipboard.Entry, selection: ReplaceSelection) void {
    const text = entry.text;
    if (text.len == 0) return;
    const lines = std.mem.count(u8, text, "\n") + @intFromBool(!ends_with_newline(text));
    if (selection == .lines) return record_visual_area(.line, .{ .row = begin.row }, .{ .row = begin.row + lines - 1 });
    if (entry.match_meta(linewise)) {
        var end: Cursor = .{ .row = begin.row + lines };
        end.move_end(root, ed.metrics);
        move_cursor_off_eol(root, &end, ed.metrics);
        return record_visual_area(.char, .{ .row = begin.row + 1 }, end);
    }
    const pos = root.get_byte_pos(begin, ed.metrics, .lf) catch return;
    record_visual_area(.char, begin, root.byte_offset_to_line_and_col(pos + text.len - 1, ed.metrics, .lf));
}

fn replace_selection(ed: *Editor, root: Buffer.Root, cursel: *CurSel, entry: tui.Clipboard.Entry, cut_text: []const u8, selection: ReplaceSelection, allocator: Allocator) !Buffer.Root {
    const text = entry.text;
    const cursor = &cursel.cursor;
    switch (selection) {
        .chars => {
            if (!entry.match_meta(linewise))
                return insert_line_vim(ed, root, cursel, text, allocator);
            const lines = try std.mem.concat(ed.allocator, u8, &.{ "\n", text, if (ends_with_newline(text)) "" else "\n" });
            defer ed.allocator.free(lines);
            const root_ = try insert_line_vim(ed, root, cursel, lines, allocator);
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
            const root_ = try insert_line_vim(ed, root, cursel, lines, allocator);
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
        ed.select_line_at_cursor(root, primary, .include_eol);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
        clipboard.add_chunk(cut_text);
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
}

fn copy_selections_to_start(ed: *Editor) command.Result {
    try copy_selections(ed);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel| {
        var begin = sel;
        begin.normalize();
        collapse_to(cursel, begin.begin);
    };
}

fn copy_selections(ed: *Editor) command.Result {
    const root = ed.buf_root() catch return;
    const clipboard = tui.clipboard();
    clipboard.start_group();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel|
        clipboard.add_chunk(try Editor.copy_selection(root, sel, clipboard.allocator, ed.metrics));
}

fn move_cursors(ctx: command.Context, move: Editor.cursor_operator_const) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    var repeat: usize = 1;
    _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        cursel.disable_selection();
        for (0..@max(repeat, 1)) |_| move(root, &cursel.cursor, ed.metrics) catch break;
    };
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

fn is_last_char_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    const line_width = root.line_width(cursor.row, metrics) catch return true;
    return line_width == 0 or cursor.col >= line_width - 1;
}

fn is_eol_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    const line_width = root.line_width(cursor.row, metrics) catch return true;
    return line_width == 0 or cursor.col >= line_width;
}

fn move_cursor_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.col > 0) cursor.move_left(root, metrics) catch {};
}

fn move_cursor_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (!is_last_char_vim(root, cursor, metrics)) cursor.move_right(root, metrics) catch {};
}

fn clamp_vertical_move_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (!is_eol_vim(root, cursor, metrics)) return;
    const target = cursor.target;
    try move_cursor_left_vim(root, cursor, metrics);
    cursor.target = target;
}

fn move_cursor_up_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try cursor.move_up(root, metrics);
    try clamp_vertical_move_vim(root, cursor, metrics);
}

fn move_cursor_down_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    try cursor.move_down(root, metrics);
    try clamp_vertical_move_vim(root, cursor, metrics);
}

fn move_cursor_up_visual(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try cursor.move_up(root, metrics);
}

fn move_cursor_down_visual(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    try cursor.move_down(root, metrics);
}

fn move_scroll_half_page(ctx: command.Context, direction: enum { up, down }) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const screen_cursor = ed.screen_cursor(&ed.get_primary().cursor);
    const root = try ed.buf_root();
    const move: Editor.cursor_view_operator_const = switch (direction) {
        .up => move_cursor_half_page_up_vim,
        .down => move_cursor_half_page_down_vim,
    };
    ed.with_cursors_and_view_const(root, move, &ed.view) catch {};
    if (screen_cursor) |cursor| {
        const new_cursor_row = ed.get_primary().cursor.row;
        ed.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
    } else ed.clamp(ctx.now);
}

fn move_cursor_half_page_up_vim(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row == 0) return error.Stop;
    cursor.move_half_page_up(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

fn move_cursor_half_page_down_vim(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    cursor.move_half_page_down(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

fn move_cursor_to_line_start_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) void {
    cursor.row = @min(cursor.row, last_line_vim(root, metrics));
    move_cursor_first_non_blank(root, cursor, metrics);
    cursor.target = cursor.col;
}

fn visual_scroll(ctx: command.Context, move: Editor.cursor_view_operator_const) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const screen_cursor = ed.screen_cursor(&ed.get_primary().cursor);
    if (visual_block_range(ed)) |range| {
        var head = range.head;
        move(root, &head, &ed.view, ed.metrics) catch {};
        try visual_block_set(ed, root, range.anchor, head);
    } else {
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const line = is_visual_line(cursel);
            var range = if (line) visual_line_range_of(cursel) else visual_range_of(root, cursel, ed.metrics);
            move(root, &range.head, &ed.view, ed.metrics) catch {};
            if (line)
                visual_line_set_range(root, cursel, range.anchor, range.head, ed.metrics)
            else
                visual_set_range(root, cursel, range.anchor, range.head, ed.metrics);
        };
        ed.collapse_cursors();
    }
    if (screen_cursor) |cursor| {
        const new_cursor_row = ed.get_primary().cursor.row;
        ed.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
    } else ed.clamp(ctx.now);
}

fn visual_cursor_half_page_up(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row == 0) return error.Stop;
    cursor.move_half_page_up(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

fn visual_cursor_half_page_down(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    cursor.move_half_page_down(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

fn visual_cursor_page_up(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row == 0) return error.Stop;
    cursor.move_page_up(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

fn visual_cursor_page_down(root: Buffer.Root, cursor: *Cursor, view: *const Buffer.View, metrics: Buffer.Metrics) error{Stop}!void {
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    cursor.move_page_down(root, view, metrics);
    move_cursor_to_line_start_vim(root, cursor, metrics);
}

const CutRange = struct { sel: Selection, linewise: bool = false, start: ?Cursor = null };
const CutRangeFn = *const fn (root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange;

const ChangeOp = enum { cut, change };

const RangeOp = enum { cut, change, copy };

const FnRange = struct {
    f: CutRangeFn,
    count: usize,

    fn range(self: FnRange, root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) ?CutRange {
        return self.f(root, cursor, self.count, metrics);
    }
};

fn cut_count_range(ctx: command.Context, range: CutRangeFn, op: ChangeOp) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    var count: usize = 1;
    _ = ctx.args.match(.{tp.extract(&count)}) catch false;
    _ = try range_op(ed, ctx, switch (op) {
        .cut => .cut,
        .change => .change,
    }, FnRange{ .f = range, .count = @max(count, 1) });
}

fn range_op(ed: *Editor, ctx: command.Context, op: RangeOp, ranges: anytype) !bool {
    if (op == .copy) return copy_ranges(ed, ctx, ranges);
    const pause = op == .change and !ed.pause_undo;
    if (pause) try ed.pause_undo_history(ctx);
    errdefer if (pause) ed.resume_undo_history(ctx) catch {};
    const b = try ed.buf_for_update();
    var root = b.root;
    const clipboard = tui.clipboard();
    var cut_any = false;
    var all_linewise = true;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const r: CutRange = if (cursel.selection) |sel| .{ .sel = sel } else ranges.range(root, cursel.cursor, ed.metrics) orelse continue;
        if (r.sel.empty()) continue;
        if (!cut_any) clipboard.start_group();
        cut_any = true;
        if (!r.linewise) all_linewise = false;
        cursel.selection = r.sel;
        if (r.linewise and op == .change) {
            root = try change_lines_of(ed, root, cursel, clipboard.allocator, b.allocator);
            continue;
        }
        const cut_text, root = try ed.cut_selection(root, cursel, clipboard.allocator);
        clipboard.add_chunk(cut_text);
        if (r.linewise) {
            cursel.cursor.row = @min(cursel.cursor.row, last_line_vim(root, ed.metrics));
            move_cursor_first_non_blank(root, &cursel.cursor, ed.metrics);
        }
    };
    if (!cut_any) {
        if (pause) try ed.resume_undo_history(ctx);
        return false;
    }
    if (all_linewise) try tag_linewise();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (op == .cut) move_cursor_off_eol(root, &cursel.cursor, ed.metrics);
        cursel.cursor.target = cursel.cursor.col;
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
    return true;
}

fn copy_ranges(ed: *Editor, ctx: command.Context, ranges: anytype) !bool {
    const root = try ed.buf_root();
    const clipboard = tui.clipboard();
    var copied_any = false;
    var all_linewise = true;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const r = ranges.range(root, cursel.cursor, ed.metrics) orelse continue;
        if (r.sel.empty()) continue;
        if (!copied_any) clipboard.start_group();
        copied_any = true;
        if (!r.linewise) all_linewise = false;
        clipboard.add_chunk(try Editor.copy_selection(root, r.sel, clipboard.allocator, ed.metrics));
        var sel = r.sel;
        sel.normalize();
        collapse_to(cursel, r.start orelse sel.begin);
    };
    if (!copied_any) return false;
    if (all_linewise) try tag_linewise();
    ed.clamp(ctx.now);
    return true;
}

fn change_lines_of(ed: *Editor, root_: Buffer.Root, cursel: *CurSel, clipboard_allocator: Allocator, allocator: Allocator) !Buffer.Root {
    var root = root_;
    const sel = cursel.selection orelse return root;
    var indent_end = sel.begin;
    move_cursor_first_non_blank(root, &indent_end, ed.metrics);
    const indent = try Editor.copy_selection(root, .{ .begin = sel.begin, .end = indent_end }, ed.allocator, ed.metrics);
    defer ed.allocator.free(indent);

    const cut_text, root = try ed.cut_selection(root, cursel, clipboard_allocator);
    tui.clipboard().add_chunk(cut_text);
    const line = try std.mem.concat(ed.allocator, u8, &.{ indent, if (ends_with_newline(cut_text)) "\n" else "" });
    defer ed.allocator.free(line);
    if (line.len > 0) root = try insert_line_vim(ed, root, cursel, line, allocator);
    move_cursor_first_non_blank(root, &cursel.cursor, ed.metrics);
    mark_unused_indent(root, cursel, ed.metrics);
    return root;
}

fn is_in_indent_vim(root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) bool {
    var first = cursor;
    move_cursor_first_non_blank(root, &first, metrics);
    return cursor.col <= first.col;
}

fn is_blank_to_eol_vim(root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) bool {
    const line_width = root.line_width(cursor.row, metrics) catch return true;
    var pos = cursor;
    while (pos.col < line_width) : (pos.move_right(root, metrics) catch return true)
        if (!Editor.is_whitespace_at_cursor(root, &pos, metrics)) return false;
    return true;
}

fn exclusive_range_vim(root: Buffer.Root, begin: Cursor, end: Cursor, op: ChangeOp, metrics: Buffer.Metrics) CutRange {
    if (end.row > begin.row) {
        var lines: Selection = .{ .begin = .{ .row = begin.row, .col = 0 }, .end = .{ .row = end.row, .col = 0 } };
        if (end.col == 0) {
            if (is_in_indent_vim(root, begin, metrics)) return .{ .sel = lines, .linewise = true };
            var line_end: Cursor = .{ .row = end.row - 1, .col = 0 };
            line_end.move_end(root, metrics);
            return .{ .sel = .{ .begin = begin, .end = line_end } };
        }
        if (op == .cut and is_in_indent_vim(root, begin, metrics) and is_blank_to_eol_vim(root, end, metrics)) {
            lines.end.move_end(root, metrics);
            lines.end.move_right(root, metrics) catch {};
            return .{ .sel = lines, .linewise = true };
        }
    }
    return .{ .sel = .{ .begin = begin, .end = end } };
}

fn word_right_range_op(root: Buffer.Root, cursor: Cursor, count: usize, op: ChangeOp, metrics: Buffer.Metrics) CutRange {
    return word_right_range_kind(root, cursor, count, .word, op, metrics);
}

fn word_right_range_kind(root: Buffer.Root, cursor: Cursor, count: usize, kind: WordKind, op: ChangeOp, metrics: Buffer.Metrics) CutRange {
    var end = cursor;
    for (0..count) |i| fwd_word_vim(root, &end, kind, i == count - 1, metrics) catch break;
    return exclusive_range_vim(root, cursor, end, op, metrics);
}

fn word_left_range_op(root: Buffer.Root, cursor: Cursor, count: usize, op: ChangeOp, metrics: Buffer.Metrics) CutRange {
    var begin = cursor;
    for (0..count) |_| bck_word_vim(root, &begin, .word, metrics) catch break;
    return exclusive_range_vim(root, begin, cursor, op, metrics);
}

fn char_right_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    const line_width = root.line_width(cursor.row, metrics) catch return null;
    var end = cursor;
    for (0..count) |_| {
        if (end.col >= line_width) break;
        end.move_right(root, metrics) catch break;
    }
    return .{ .sel = .{ .begin = cursor, .end = end } };
}

fn word_right_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return word_right_range_op(root, cursor, count, .cut, metrics);
}

fn word_left_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return word_left_range_op(root, cursor, count, .cut, metrics);
}

fn change_word_left_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return word_left_range_op(root, cursor, count, .change, metrics);
}

fn change_word_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return change_word_range_kind(root, cursor, count, .word, metrics);
}

fn change_word_range_kind(root: Buffer.Root, cursor: Cursor, count: usize, kind: WordKind, metrics: Buffer.Metrics) ?CutRange {
    if (word_class_vim(root, &cursor, kind, metrics) == .blank)
        return word_right_range_kind(root, cursor, count, kind, .change, metrics);
    var end = cursor;
    for (0..count) |i| end_word_vim(root, &end, kind, i == 0, metrics) catch break;
    if (word_class_vim(root, &end, kind, metrics) != .blank)
        end.move_right(root, metrics) catch {};
    return .{ .sel = .{ .begin = cursor, .end = end } };
}

fn line_end_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics, allow_linewise: bool) ?CutRange {
    const last = last_line_vim(root, metrics);
    if (count > 1 and cursor.row >= last) return null;
    const end_row = @min(cursor.row + count - 1, last);
    if (allow_linewise and end_row > cursor.row) {
        var first = cursor;
        move_cursor_first_non_blank(root, &first, metrics);
        if (cursor.col <= first.col) {
            var sel: Selection = .{ .begin = .{ .row = cursor.row, .col = 0 }, .end = .{ .row = end_row, .col = 0 } };
            sel.end.move_end(root, metrics);
            sel.end.move_right(root, metrics) catch {};
            return .{ .sel = sel, .linewise = true };
        }
    }
    var end: Cursor = .{ .row = end_row, .col = 0 };
    end.move_end(root, metrics);
    return .{ .sel = .{ .begin = cursor, .end = end } };
}

fn cut_to_end_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return line_end_range(root, cursor, count, metrics, true);
}

fn change_to_end_range(root: Buffer.Root, cursor: Cursor, count: usize, metrics: Buffer.Metrics) ?CutRange {
    return line_end_range(root, cursor, count, metrics, false);
}

fn insert_chars_vim(ed: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator, placement: PastePlacement) !Buffer.Root {
    const root_del = if (cursel.selection) |_| try ed.delete_selection(root, cursel, allocator) else root;
    const cursor = &cursel.cursor;
    const line_width = root_del.line_width(cursor.row, ed.metrics) catch 0;
    if (placement == .after and cursor.col < line_width) try cursor.move_right(root_del, ed.metrics);
    const start = cursor.*;
    const root_ = try insert_line_vim(ed, root_del, cursel, text, allocator);
    if (std.mem.indexOfScalar(u8, text, '\n') == null and text.len > 0) {
        const new_line_width = root_.line_width(start.row, ed.metrics) catch 0;
        try cursor.move_to(root_, start.row, start.col + (new_line_width - line_width), ed.metrics);
        cursor.move_left(root_, ed.metrics) catch {};
    } else cursor.* = start;
    cursor.target = cursor.col;
    return root_;
}

fn insert_line_vim(ed: *Editor, root: Buffer.Root, cursel: *CurSel, s: []const u8, allocator: Allocator) !Buffer.Root {
    const root_ = if (cursel.selection) |_| try ed.delete_selection(root, cursel, allocator) else root;
    const row, const col, const root_ins = try root_.insert_chars(cursel.cursor.row, cursel.cursor.col, s, allocator, ed.metrics);
    cursel.cursor.target = cursel.cursor.col;
    ed.nudge_insert(.insert(.{ .begin = cursel.cursor, .end = .{ .row = row, .col = col } }, root_, root_ins, ed.metrics), cursel, s.len);
    return root_ins;
}

fn is_word_boundary_left_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_left(root, metrics) catch return true;
    if (Editor.is_whitespace_at_cursor(root, &next, metrics)) return true;
    return Editor.is_non_word_char_at_cursor(root, cursor, metrics) != Editor.is_non_word_char_at_cursor(root, &next, metrics);
}

fn is_word_boundary_right_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_right(root, metrics) catch return true;
    if (Editor.is_whitespace_at_cursor(root, &next, metrics)) return true;
    return Editor.is_non_word_char_at_cursor(root, cursor, metrics) != Editor.is_non_word_char_at_cursor(root, &next, metrics);
}

const WordKind = enum { word, long_word };
const WordClass = enum { blank, punctuation, word };

fn word_class_vim(root: Buffer.Root, cursor: *const Cursor, kind: WordKind, metrics: Buffer.Metrics) WordClass {
    const line_width = root.line_width(cursor.row, metrics) catch return .blank;
    if (cursor.col >= line_width) return .blank;
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return .blank;
    if (kind == .long_word) return .punctuation;
    return if (Editor.is_non_word_char_at_cursor(root, cursor, metrics)) .punctuation else .word;
}

fn is_empty_line_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return cursor.col == 0 and (root.line_width(cursor.row, metrics) catch 0) == 0;
}

const WordStep = enum { in_line, onto_eol, next_line };

fn word_step_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!WordStep {
    const line_width = root.line_width(cursor.row, metrics) catch return error.Stop;
    if (cursor.col < line_width) {
        try cursor.move_right(root, metrics);
        return if (cursor.col >= line_width) .onto_eol else .in_line;
    }
    if (cursor.row >= last_line_vim(root, metrics)) return error.Stop;
    cursor.* = .{ .row = cursor.row + 1, .col = 0 };
    return .next_line;
}

fn word_step_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try cursor.move_left(root, metrics);
}

fn fwd_word_vim(root: Buffer.Root, cursor: *Cursor, kind: WordKind, stop_at_eol: bool, metrics: Buffer.Metrics) error{Stop}!void {
    const class = word_class_vim(root, cursor, kind, metrics);
    const last_line = cursor.row >= last_line_vim(root, metrics);
    const step = try word_step_right_vim(root, cursor, metrics);
    if (step != .in_line and last_line) return error.Stop;
    if (step != .in_line and stop_at_eol) return;
    if (class != .blank) while (word_class_vim(root, cursor, kind, metrics) == class) {
        const s = word_step_right_vim(root, cursor, metrics) catch return;
        if (s != .in_line and stop_at_eol) return;
    };
    while (word_class_vim(root, cursor, kind, metrics) == .blank) {
        if (is_empty_line_vim(root, cursor, metrics)) return;
        const s = word_step_right_vim(root, cursor, metrics) catch return;
        if (s != .in_line and stop_at_eol) return;
    }
}

fn bck_word_vim(root: Buffer.Root, cursor: *Cursor, kind: WordKind, metrics: Buffer.Metrics) error{Stop}!void {
    try word_step_left_vim(root, cursor, metrics);
    while (word_class_vim(root, cursor, kind, metrics) == .blank) {
        if (is_empty_line_vim(root, cursor, metrics)) return;
        word_step_left_vim(root, cursor, metrics) catch return;
    }
    const class = word_class_vim(root, cursor, kind, metrics);
    while (word_class_vim(root, cursor, kind, metrics) == class)
        word_step_left_vim(root, cursor, metrics) catch return;
    _ = word_step_right_vim(root, cursor, metrics) catch {};
}

fn end_word_vim(root: Buffer.Root, cursor: *Cursor, kind: WordKind, stop: bool, metrics: Buffer.Metrics) error{Stop}!void {
    const class = word_class_vim(root, cursor, kind, metrics);
    _ = try word_step_right_vim(root, cursor, metrics);
    if (class != .blank and word_class_vim(root, cursor, kind, metrics) == class) {
        while (word_class_vim(root, cursor, kind, metrics) == class)
            _ = try word_step_right_vim(root, cursor, metrics);
    } else if (!stop or class == .blank) {
        while (word_class_vim(root, cursor, kind, metrics) == .blank)
            _ = try word_step_right_vim(root, cursor, metrics);
        const next_class = word_class_vim(root, cursor, kind, metrics);
        while (word_class_vim(root, cursor, kind, metrics) == next_class)
            _ = try word_step_right_vim(root, cursor, metrics);
    }
    word_step_left_vim(root, cursor, metrics) catch {};
}

fn word_move_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics, direction: enum { word_right, word_left, word_end }, kind: WordKind, mode: enum { normal, visual }) error{Stop}!void {
    const start = cursor.*;
    errdefer cursor.* = start;
    switch (direction) {
        .word_right => try fwd_word_vim(root, cursor, kind, false, metrics),
        .word_left => try bck_word_vim(root, cursor, kind, metrics),
        .word_end => try end_word_vim(root, cursor, kind, false, metrics),
    }
    if (mode == .normal) move_cursor_off_eol(root, cursor, metrics);
    cursor.target = cursor.col;
}

fn move_cursor_word_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_right, .word, .normal);
}

fn move_cursor_word_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_left, .word, .normal);
}

fn move_cursor_word_right_end_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_end, .word, .normal);
}

fn move_cursor_long_word_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_right, .long_word, .normal);
}

fn move_cursor_long_word_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_left, .long_word, .normal);
}

fn move_cursor_long_word_right_end_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_end, .long_word, .normal);
}

// in the visual modes the head can go one past the last character, onto the line end
fn visual_cursor_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (is_eol_vim(root, cursor, metrics)) return error.Stop;
    try cursor.move_right(root, metrics);
}

fn visual_cursor_word_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_right, .word, .visual);
}

fn visual_cursor_word_left(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_left, .word, .visual);
}

fn visual_cursor_word_right_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_end, .word, .visual);
}

fn visual_cursor_long_word_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_right, .long_word, .visual);
}

fn visual_cursor_long_word_left(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_left, .long_word, .visual);
}

fn visual_cursor_long_word_right_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try word_move_vim(root, cursor, metrics, .word_end, .long_word, .visual);
}

const VisualRange = struct { anchor: Cursor, head: Cursor };

fn visual_range_of(root: Buffer.Root, cursel: *const CurSel, metrics: Buffer.Metrics) VisualRange {
    const sel = cursel.selection orelse return .{ .anchor = cursel.cursor, .head = cursel.cursor };
    if (sel.empty()) return .{ .anchor = sel.begin, .head = sel.begin };
    var range: VisualRange = .{ .anchor = sel.begin, .head = sel.end };
    if (sel.is_reversed())
        range.anchor.move_left(root, metrics) catch {}
    else
        range.head.move_left(root, metrics) catch {};
    range.head.target = cursel.cursor.target;
    return range;
}

fn visual_set_range(root: Buffer.Root, cursel: *CurSel, anchor: Cursor, head: Cursor, metrics: Buffer.Metrics) void {
    var sel: Selection = .{ .begin = anchor, .end = head };
    const edge = if (anchor.right_of(head)) &sel.begin else &sel.end;
    edge.move_right(root, metrics) catch {};
    // the final newline of the buffer is never part of a visual selection
    const last = last_line_vim(root, metrics);
    if (edge.row > last) {
        edge.* = .{ .row = last, .col = 0 };
        edge.move_end(root, metrics);
    }
    cursel.selection = sel;
    cursel.cursor = head;
    record_visual_area(.char, anchor, head);
}

fn visual_line_anchor_col(cursel: *const CurSel) ?usize {
    var col: usize = 0;
    return if (cursel.match_meta(.{ "vla", cbor.extract(&col) })) col else null;
}

fn is_visual_line(cursel: *const CurSel) bool {
    return visual_line_anchor_col(cursel) != null;
}

fn visual_line_range_of(cursel: *const CurSel) VisualRange {
    const head = cursel.cursor;
    const row = if (cursel.selection) |sel| sel.begin.row else head.row;
    const col = visual_line_anchor_col(cursel) orelse 0;
    return .{ .anchor = .{ .row = row, .col = col, .target = col }, .head = head };
}

fn visual_line_set_range(root: Buffer.Root, cursel: *CurSel, anchor: Cursor, head: Cursor, metrics: Buffer.Metrics) void {
    var begin: Cursor = .{ .row = anchor.row };
    var end: Cursor = .{ .row = head.row };
    if (head.row < anchor.row) begin.move_end(root, metrics) else end.move_end(root, metrics);
    cursel.selection = .{ .begin = begin, .end = end };
    cursel.cursor = head;
    cursel.set_meta_fixed(.{ "vla", anchor.col });
    record_visual_area(.line, anchor, head);
}

// The block head is the primary cursel. Every cursel of the block holds the anchor in its meta.
fn visual_block_anchor(cursel: *const CurSel) ?Cursor {
    var anchor: Cursor = .{};
    if (!cursel.match_meta(.{ "vbl", cbor.extract(&anchor.row), cbor.extract(&anchor.col) })) return null;
    anchor.target = anchor.col;
    return anchor;
}

fn visual_block_range(ed: *Editor) ?VisualRange {
    const primary = ed.get_primary();
    return .{ .anchor = visual_block_anchor(primary) orelse return null, .head = primary.cursor };
}

const visual_block_eol = std.math.maxInt(u32);

fn visual_block_columns(root: Buffer.Root, range: VisualRange, metrics: Buffer.Metrics) struct { left: usize, right: usize, eol: bool } {
    const eol = range.head.target == visual_block_eol;
    const head_col = if (eol) root.line_width(range.head.row, metrics) catch 0 else range.head.col;
    return .{ .left = @min(range.anchor.col, head_col), .right = @max(range.anchor.col, head_col), .eol = eol };
}

fn visual_block_top_left(root: Buffer.Root, range: VisualRange, metrics: Buffer.Metrics) Cursor {
    return .{ .row = @min(range.anchor.row, range.head.row), .col = visual_block_columns(root, range, metrics).left };
}

fn visual_block_set(ed: *Editor, root: Buffer.Root, anchor: Cursor, head: Cursor) error{OutOfMemory}!void {
    record_visual_area(.block, anchor, head);
    const cols = visual_block_columns(root, .{ .anchor = anchor, .head = head }, ed.metrics);
    ed.cursels.clearRetainingCapacity();
    var row = anchor.row;
    while (true) : (row = if (head.row > row) row + 1 else row - 1) {
        const width = root.line_width(row, ed.metrics) catch 0;
        var begin: Cursor = .{ .row = row, .col = @min(cols.left, width) };
        var end: Cursor = .{ .row = row, .col = @min(cols.right, width) };
        if (cols.eol) end.col = width else if (end.col < width) end.move_right(root, ed.metrics) catch {};
        begin.target = begin.col;
        end.target = end.col;
        var cursel: CurSel = .{ .selection = .{ .begin = begin, .end = end } };
        cursel.cursor = if (row == head.row) head else .{ .row = row, .col = @min(head.col, width), .target = head.target };
        cursel.set_meta_fixed(.{ "vbl", anchor.row, anchor.col });
        (try ed.cursels.addOne(ed.allocator)).* = cursel;
        if (row == head.row) break;
    }
}

// Leaves only the head of a block, without selection, and returns the block range.
fn visual_block_to_primary(ed: *Editor) error{OutOfMemory}!?VisualRange {
    const range = visual_block_range(ed) orelse return null;
    var primary = ed.get_primary().*;
    primary.meta = .empty;
    primary.selection = null;
    ed.cursels.clearRetainingCapacity();
    (try ed.cursels.addOne(ed.allocator)).* = primary;
    return range;
}

fn visual_block_sort(ed: *Editor) void {
    std.mem.sort(?CurSel, ed.cursels.items, {}, struct {
        fn less(_: void, a: ?CurSel, b: ?CurSel) bool {
            const a_row = if (a) |c| c.cursor.row else 0;
            const b_row = if (b) |c| c.cursor.row else 0;
            return a_row < b_row;
        }
    }.less);
}

const VisualBlockCutRange = enum { block, to_end };

fn visual_block_cut_op(ctx: command.Context, op: ChangeOp, cut_range: VisualBlockCutRange) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    var range = visual_block_range(ed) orelse return;
    if (cut_range == .to_end) {
        range.head.move_end(root, ed.metrics);
        try visual_block_set(ed, root, range.anchor, range.head);
    }
    const top_left = visual_block_top_left(root, range, ed.metrics);
    visual_block_sort(ed);
    try copy_selections(ed);
    try tag_blockwise(ed, root, range);
    // rows that end before the block are not changed, but one cursor stays
    var i: usize = 0;
    while (i < ed.cursels.items.len and ed.cursels.items.len > 1) {
        const sel = if (ed.cursels.items[i]) |c| c.selection else null;
        const skip = if (sel) |sel_| switch (op) {
            .cut => sel_.empty(),
            .change => sel_.begin.col < top_left.col,
        } else true;
        if (skip) {
            _ = ed.cursels.orderedRemove(i);
        } else i += 1;
    }
    const primary_sel = ed.get_primary().selection;
    if (primary_sel != null and primary_sel.?.empty()) {
        ed.get_primary().selection = null;
    } else {
        const b = try ed.buf_for_update();
        var new_root = b.root;
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel| {
            if (sel.empty()) {
                cursel.selection = null;
                continue;
            }
            new_root = try ed.delete_selection(new_root, cursel, b.allocator);
        };
        try ed.update_buf(new_root, ctx.now);
    }
    if (op == .change) {
        visual_block_sort(ed);
        return try visual_block_insert_mark(ed, .change, top_left.col);
    }
    var primary = ed.get_primary().*;
    primary.selection = null;
    primary.cursor = top_left;
    ed.cursels.clearRetainingCapacity();
    (try ed.cursels.addOne(ed.allocator)).* = primary;
    const new_root = try ed.buf_root();
    move_cursor_off_eol(new_root, &ed.get_primary().cursor, ed.metrics);
    ed.get_primary().cursor.target = ed.get_primary().cursor.col;
    ed.clamp(ctx.now);
}

fn visual_block_insert_at(ctx: command.Context, side: enum { left, right }) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    const range = visual_block_range(ed) orelse return;
    const cols = visual_block_columns(root, range, ed.metrics);
    const top_row = @min(range.anchor.row, range.head.row);
    const bottom_row = @max(range.anchor.row, range.head.row);
    ed.cursels.clearRetainingCapacity();
    for (top_row..bottom_row + 1) |row| {
        const width = root.line_width(row, ed.metrics) catch 0;
        const col = switch (side) {
            .left => if (width >= cols.left) cols.left else continue,
            .right => if (cols.eol) width else cols.right + 1,
        };
        (try ed.cursels.addOne(ed.allocator)).* = .{ .cursor = .{ .row = row, .col = @min(col, width), .target = col } };
    }
    if (ed.cursels.items.len == 0)
        (try ed.cursels.addOne(ed.allocator)).* = .{ .cursor = .{ .row = top_row, .col = cols.left, .target = cols.left } };
    if (side == .right and !cols.eol) {
        // pad the rows that end before the block with spaces
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const width = root.line_width(cursel.cursor.row, ed.metrics) catch 0;
            if (width >= cursel.cursor.target) continue;
            const pad = try ed.allocator.alloc(u8, cursel.cursor.target - width);
            defer ed.allocator.free(pad);
            @memset(pad, ' ');
            root = try ed.insert(root, cursel, pad, b.allocator);
            cursel.set_meta_fixed(.{ "vbp", width });
        };
        try ed.update_buf(root, ctx.now);
    }
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        cursel.cursor.target = cursel.cursor.col;
    };
    try visual_block_insert_mark(ed, switch (side) {
        .left => .insert,
        .right => .append,
    }, cols.left);
    ed.clamp(ctx.now);
}

const VisualBlockInsert = enum(u8) { insert, append, change };

fn visual_block_insert_mark(ed: *Editor, kind: VisualBlockInsert, left: usize) error{OutOfMemory}!void {
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const padded_from = visual_block_padded_from(cursel) orelse cursel.cursor.col;
        return ed.set_cursel_meta(cursel, .{ "vbx", @backingInt(kind), cursel.cursor.row, cursel.cursor.col, left, padded_from });
    };
}

fn visual_block_padded_from(cursel: *const CurSel) ?usize {
    var width: usize = 0;
    if (cursel.match_meta(.{ "vbp", cbor.extract(&width) })) return width;
    var padded_from: usize = 0;
    if (cursel.match_meta(.{ "vbx", cbor.any, cbor.any, cbor.any, cbor.any, cbor.extract(&padded_from) })) return padded_from;
    return null;
}

fn visual_block_remove_padding(ed: *Editor, ctx: command.Context) command.Result {
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const width = visual_block_padded_from(cursel) orelse continue;
        if (width >= cursel.cursor.col) continue;
        cursel.selection = .{ .begin = .{ .row = cursel.cursor.row, .col = width }, .end = cursel.cursor };
        root = try ed.delete_selection(root, cursel, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
}

fn visual_block_insert_exit(ed: *Editor, ctx: command.Context) !bool {
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        var kind: u8 = 0;
        var row: usize = 0;
        var col: usize = 0;
        var left: usize = 0;
        if (!cursel.match_meta(.{ "vbx", cbor.extract(&kind), cbor.extract(&row), cbor.extract(&col), cbor.extract(&left), cbor.any })) continue;
        const typed = cursel.cursor.row != row or cursel.cursor.col != col;
        if (kind == @backingInt(VisualBlockInsert.append) and !typed) try visual_block_remove_padding(ed, ctx);
        var kept = cursel.*;
        kept.meta = .empty;
        ed.cursels.clearRetainingCapacity();
        (try ed.cursels.addOne(ed.allocator)).* = kept;
        const primary = ed.get_primary();
        if (kind == @backingInt(VisualBlockInsert.change) or !typed) return false;
        collapse_to(primary, .{ .row = row, .col = left });
        return true;
    };
    return false;
}

fn visual_cursor_to_head(ed: *Editor, root: Buffer.Root) void {
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
        if (cursel.selection != null) {
            cursel.cursor = visual_range_of(root, cursel, ed.metrics).head;
        };
}

fn visual_move(ctx: command.Context, move: Editor.cursor_operator_const) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    var repeat: usize = 1;
    _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
    if (visual_block_range(ed)) |range| {
        var head = range.head;
        for (0..repeat) |_| move(root, &head, ed.metrics) catch break;
        try visual_block_set(ed, root, range.anchor, head);
        return ed.clamp(ctx.now);
    }
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const line = is_visual_line(cursel);
        var range = if (line) visual_line_range_of(cursel) else visual_range_of(root, cursel, ed.metrics);
        for (0..repeat) |_| move(root, &range.head, ed.metrics) catch break;
        if (line)
            visual_line_set_range(root, cursel, range.anchor, range.head, ed.metrics)
        else
            visual_set_range(root, cursel, range.anchor, range.head, ed.metrics);
    };
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

fn visual_move_arg(ctx: command.Context, move: Editor.cursor_operator_const_arg) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    if (visual_block_range(ed)) |range| {
        var head = range.head;
        move(root, &head, ctx, ed.metrics) catch {};
        try visual_block_set(ed, root, range.anchor, head);
        return ed.clamp(ctx.now);
    }
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const line = is_visual_line(cursel);
        var range = if (line) visual_line_range_of(cursel) else visual_range_of(root, cursel, ed.metrics);
        move(root, &range.head, ctx, ed.metrics) catch {};
        if (line)
            visual_line_set_range(root, cursel, range.anchor, range.head, ed.metrics)
        else
            visual_set_range(root, cursel, range.anchor, range.head, ed.metrics);
    };
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

fn move_cursor_first_non_blank_op(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    move_cursor_first_non_blank(root, cursor, metrics);
}

fn mark_unused_indent(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) void {
    const cursor = cursel.cursor;
    if (cursor.col == 0) return;
    const line_width = root.line_width(cursor.row, metrics) catch return;
    if (cursor.col != line_width or !is_in_indent_vim(root, cursor, metrics)) return;
    cursel.set_meta_fixed(.{ "vai", cursor.row, cursor.col });
}

fn join_lines(ed: *Editor, root_: Buffer.Root, cursel: *CurSel, joins: usize, allocator: Allocator) !Buffer.Root {
    var root = root_;
    const row = cursel.cursor.row;
    var end = try root.line_width(row, ed.metrics);
    var ends_blank = end > 0 and (Cursor{ .row = row, .col = end - 1 }).test_at(root, is_tab_or_space, ed.metrics);
    for (0..joins) |_| {
        var next: Cursor = .{ .row = row + 1 };
        move_cursor_first_non_blank(root, &next, ed.metrics);
        const next_width = try root.line_width(row + 1, ed.metrics);
        const next_empty = next.col >= next_width;
        const paren = !next_empty and next.test_at(root, is_close_paren, ed.metrics);
        cursel.selection = .{ .begin = .{ .row = row, .col = end }, .end = next };
        root = try ed.delete_selection(root, cursel, allocator);
        cursel.selection = null;
        cursel.cursor = .{ .row = row, .col = end, .target = end };
        const space = !next_empty and !paren and end > 0 and !ends_blank;
        if (space) {
            root = try ed.insert(root, cursel, " ", allocator);
            cursel.cursor = .{ .row = row, .col = end, .target = end };
        }
        const join_col = end;
        end = try root.line_width(row, ed.metrics);
        if (!next_empty) ends_blank = (Cursor{ .row = row, .col = end - 1 }).test_at(root, is_tab_or_space, ed.metrics) else ends_blank = false;
        cursel.cursor = .{ .row = row, .col = join_col, .target = join_col };
    }
    move_cursor_off_eol(root, &cursel.cursor, ed.metrics);
    return root;
}

fn is_close_paren(c: []const u8) bool {
    return c[0] == ')';
}

fn repeat_insert(ed: *Editor, ctx: command.Context) command.Result {
    const repeat = state().insert_repeat;
    state().insert_repeat = .{};
    if (repeat.count <= 1) return;
    const end = ed.get_primary().cursor;
    if (repeat.start.right_of(end)) return;
    const typed = try ed.get_selection(.{ .begin = repeat.start, .end = end }, ed.allocator);
    defer ed.allocator.free(typed);
    const text = if (repeat.lines) try std.mem.concat(ed.allocator, u8, &.{ "\n", typed }) else try ed.allocator.dupe(u8, typed);
    defer ed.allocator.free(text);
    if (text.len == 0) return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        for (1..repeat.count) |_| root = try ed.insert(root, cursel, text, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
}

fn remove_unused_indent(ed: *Editor, ctx: command.Context) command.Result {
    const root_ = try ed.buf_root();
    const any = for (ed.cursels.items) |*cursel_| {
        if (cursel_.*) |*cursel| if (is_unused_indent(root_, cursel, ed.metrics)) break true;
    } else false;
    if (!any) return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (!is_unused_indent(root, cursel, ed.metrics)) continue;
        cursel.meta = .empty;
        cursel.selection = .{ .begin = .{ .row = cursel.cursor.row, .col = 0 }, .end = cursel.cursor };
        root = try ed.delete_selection(root, cursel, b.allocator);
        cursel.selection = null;
    };
    try ed.update_buf(root, ctx.now);
}

fn is_unused_indent(root: Buffer.Root, cursel: *const CurSel, metrics: Buffer.Metrics) bool {
    var row: usize = 0;
    var col: usize = 0;
    if (!cursel.match_meta(.{ "vai", cbor.extract(&row), cbor.extract(&col) })) return false;
    if (cursel.cursor.row != row or cursel.cursor.col != col) return false;
    const line_width = root.line_width(row, metrics) catch return false;
    return line_width == col and is_in_indent_vim(root, cursel.cursor, metrics);
}

fn indent_text(ed: *Editor, root: Buffer.Root, row: usize, allocator: Allocator) ![]const u8 {
    const begin: Cursor = .{ .row = row, .col = 0 };
    var end = begin;
    move_cursor_first_non_blank(root, &end, ed.metrics);
    return Editor.copy_selection(root, .{ .begin = begin, .end = end }, allocator, ed.metrics);
}

fn insert_line_vim_indented(ctx: command.Context, placement: PastePlacement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        cursel.selection = null;
        const row = cursel.cursor.row;
        const indent = try indent_text(ed, root, row, ed.allocator);
        defer ed.allocator.free(indent);
        switch (placement) {
            .after => {
                cursel.cursor.move_end(root, ed.metrics);
                const text = try std.mem.concat(ed.allocator, u8, &.{ "\n", indent });
                defer ed.allocator.free(text);
                root = try ed.insert(root, cursel, text, b.allocator);
            },
            .before => {
                cursel.cursor = .{ .row = row, .col = 0 };
                const text = try std.mem.concat(ed.allocator, u8, &.{ indent, "\n" });
                defer ed.allocator.free(text);
                root = try ed.insert(root, cursel, text, b.allocator);
                cursel.cursor = .{ .row = row, .col = 0 };
                cursel.cursor.move_end(root, ed.metrics);
            },
        }
        cursel.cursor.target = cursel.cursor.col;
        mark_unused_indent(root, cursel, ed.metrics);
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
}

const CountLineDefault = enum { first, last };

fn last_line_vim(root: Buffer.Root, metrics: Buffer.Metrics) usize {
    const last = root.lines() - 1;
    if (last > 0 and (root.line_width(last, metrics) catch 0) == 0) return last - 1;
    return last;
}

fn count_line(root: Buffer.Root, ctx: command.Context, default: CountLineDefault, metrics: Buffer.Metrics) usize {
    const last = last_line_vim(root, metrics);
    var line: usize = 0;
    _ = ctx.args.match(.{tp.extract(&line)}) catch false;
    if (line == 0) return switch (default) {
        .first => 0,
        .last => last,
    };
    return @min(line - 1, last);
}

fn move_cursor_to_count_line(root: Buffer.Root, cursor: *Cursor, ctx: command.Context, default: CountLineDefault, metrics: Buffer.Metrics) void {
    cursor.row = count_line(root, ctx, default, metrics);
    move_cursor_first_non_blank(root, cursor, metrics);
    cursor.target = cursor.col;
}

fn move_cursor_to_first_or_count_line(root: Buffer.Root, cursor: *Cursor, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    move_cursor_to_count_line(root, cursor, ctx, .first, metrics);
}

fn move_cursor_to_last_or_count_line(root: Buffer.Root, cursor: *Cursor, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    move_cursor_to_count_line(root, cursor, ctx, .last, metrics);
}

fn lines_to_count_line(ctx: command.Context, default: CountLineDefault, op: enum { cut, copy }) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    ed.cancel_all_selections();
    const root = try ed.buf_root();
    const cursel = ed.get_primary();
    var target = cursel.cursor;
    move_cursor_to_count_line(root, &target, ctx, default, ed.metrics);
    const start = if (target.right_of(cursel.cursor)) cursel.cursor else target;
    cursel.selection = .{
        .begin = .{ .row = @min(cursel.cursor.row, target.row), .col = 0 },
        .end = .{ .row = @max(cursel.cursor.row, target.row), .col = 0 },
    };
    try select_lines_textobject(root, cursel, ed.metrics);
    switch (op) {
        .copy => {
            try copy_selections(ed);
            try tag_linewise();
            collapse_to(cursel, start);
        },
        .cut => {
            try cut_selections(ed, ctx);
            try tag_linewise();
            const root_ = try ed.buf_root();
            cursel.cursor.row = @min(start.row, last_line_vim(root_, ed.metrics));
            move_cursor_first_non_blank(root_, &cursel.cursor, ed.metrics);
            cursel.cursor.target = cursel.cursor.col;
        },
    }
    ed.clamp(ctx.now);
}

const Block = struct { width: usize, eol: bool };

fn tag_blockwise(ed: *Editor, root: Buffer.Root, range: VisualRange) error{OutOfMemory}!void {
    const cols = visual_block_columns(root, range, ed.metrics);
    var width: usize = cols.right - cols.left + 1;
    if (cols.eol) {
        width = 0;
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel| {
            width = @max(width, sel.end.col -| sel.begin.col);
        };
    }
    const clipboard = tui.clipboard();
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "blockwise", width, cols.eol });
}

fn paste_block(ed: *Editor, root_: Buffer.Root, cursel: *CurSel, entries: []const tui.Clipboard.Entry, block: Block, count: usize, placement: PastePlacement, allocator: Allocator) !Buffer.Root {
    var root = root_;
    cursel.selection = null;
    const top = cursel.cursor.row;
    var col = cursel.cursor.col;
    if (placement == .after and col < (root.line_width(top, ed.metrics) catch 0)) {
        var next = cursel.cursor;
        next.move_right(root, ed.metrics) catch {};
        col = next.col;
    }
    for (entries, 0..) |entry, i| {
        const row = top + i;
        while (row > last_line_vim(root, ed.metrics)) {
            const last = last_line_vim(root, ed.metrics);
            _, _, root = try root.insert_chars(last, root.line_width(last, ed.metrics) catch 0, "\n", allocator, ed.metrics);
        }
        var width = root.line_width(row, ed.metrics) catch 0;
        if (width < col) {
            root = try insert_spaces(root, row, width, col - width, allocator, ed.metrics);
            width = col;
        }
        const text_follows = width > col;
        var pos = col;
        for (0..count) |n| {
            const before = root.line_width(row, ed.metrics) catch 0;
            if (entry.text.len > 0) _, _, root = try root.insert_chars(row, pos, entry.text, allocator, ed.metrics);
            const text_width = (root.line_width(row, ed.metrics) catch 0) - before;
            const pad = block.width -| text_width;
            if (pad > 0 and (!block.eol or text_follows or n + 1 < count))
                root = try insert_spaces(root, row, pos + text_width, pad, allocator, ed.metrics);
            pos += text_width + (if (!block.eol or text_follows or n + 1 < count) pad else 0);
        }
    }
    cursel.cursor = .{ .row = top, .col = col, .target = col };
    return root;
}

fn insert_spaces(root: Buffer.Root, row: usize, col: usize, n: usize, allocator: Allocator, metrics: Buffer.Metrics) !Buffer.Root {
    const spaces = try allocator.alloc(u8, n);
    defer allocator.free(spaces);
    @memset(spaces, ' ');
    _, _, const root_ = try root.insert_chars(row, col, spaces, allocator, metrics);
    return root_;
}

fn tag_linewise() error{OutOfMemory}!void {
    const clipboard = tui.clipboard();
    try clipboard.group_add_meta(clipboard.current_group(), linewise);
}

fn insert_lines(ed: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator, placement: PastePlacement) !Buffer.Root {
    var root_ = if (cursel.selection) |_| try ed.delete_selection(root, cursel, allocator) else root;
    const cursor = &cursel.cursor;
    const keep_eol = root_.length() == 0;
    switch (placement) {
        .before => {
            cursor.move_begin();
            const lines = try std.mem.concat(ed.allocator, u8, &.{ text, if (ends_with_newline(text)) "" else "\n", if (keep_eol) "\n" else "" });
            defer ed.allocator.free(lines);
            root_ = try insert_line_vim(ed, root_, cursel, lines, allocator);
        },
        .after => {
            // insert at the end of the current line so this also works on a last line without a newline
            cursor.move_end(root_, ed.metrics);
            const lines = if (keep_eol)
                try std.mem.concat(ed.allocator, u8, &.{ "\n", text, if (ends_with_newline(text)) "" else "\n" })
            else
                try std.mem.concat(ed.allocator, u8, &.{ "\n", if (ends_with_newline(text)) text[0 .. text.len - 1] else text });
            defer ed.allocator.free(lines);
            root_ = try insert_line_vim(ed, root_, cursel, lines, allocator);
            cursor.row += 1;
        },
    }
    // like vim, leave the cursor on the first non-blank of the first pasted line
    move_cursor_first_non_blank(root_, cursor, ed.metrics);
    return root_;
}

fn select_lines_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
    const sel = cursel.enable_selection();
    sel.normalize();
    sel.begin.move_begin();
    sel.end.move_end(root, metrics);
    sel.end.move_right(root, metrics) catch {}; // may be impossible to get eol (e.g., we're at eof)
}

fn move_cursor_last_char_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    cursor.move_end(root, metrics);
    move_cursor_off_eol(root, cursor, metrics);
    cursor.target = std.math.maxInt(u32);
}

fn move_cursor_off_eol(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) void {
    var line_end = cursor.*;
    line_end.move_end(root, metrics);
    if (cursor.col > 0 and cursor.col == line_end.col) cursor.move_left(root, metrics) catch {};
}

fn collapse_to(cursel: *CurSel, cursor: Cursor) void {
    cursel.cursor = cursor;
    cursel.cursor.target = cursor.col;
    cursel.selection = null;
}

fn copy_lines_and_collapse(ctx: command.Context, mode: enum { visual, visual_line }) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = ed.buf_root() catch return;
    const clipboard = tui.clipboard();
    clipboard.start_group();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const anchor_row, var head = switch (mode) {
            .visual => blk: {
                const range = visual_range_of(root, cursel, ed.metrics);
                break :blk .{ range.anchor.row, range.head };
            },
            .visual_line => blk: {
                const range = visual_line_range_of(cursel);
                break :blk .{ range.anchor.row, range.head };
            },
        };
        try select_lines_textobject(root, cursel, ed.metrics);
        if (cursel.selection) |sel|
            clipboard.add_chunk(try Editor.copy_selection(root, sel, clipboard.allocator, ed.metrics));
        if (head.row < anchor_row)
            move_cursor_off_eol(root, &head, ed.metrics)
        else
            head = .{ .row = anchor_row, .col = 0 };
        collapse_to(cursel, head);
    };
    try tag_linewise();
    ed.clamp(ctx.now);
}

fn visual_selection_to_lines() command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection != null) {
        const range = visual_range_of(root, cursel, ed.metrics);
        cursel.selection = .{
            .begin = .{ .row = @min(range.anchor.row, range.head.row), .col = 0 },
            .end = .{ .row = @max(range.anchor.row, range.head.row), .col = 0 },
        };
    };
}

fn select_lines_count(ed: *Editor, root: Buffer.Root, ctx: command.Context) error{Stop}!void {
    var count: usize = 1;
    _ = ctx.args.match(.{tp.extract(&count)}) catch false;
    if (count > 1) for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (cursel.selection != null) continue;
        const sel = cursel.enable_selection();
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

fn is_punctuation_vim(c: []const u8) bool {
    if (c.len == 0) return false;
    return switch (c[0]) {
        ' ', '\t', '\n', '\r' => false,
        else => Editor.is_non_word_char(c),
    };
}

fn select_word_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics, scope: enum { inside, around }) !void {
    var prev = cursel.cursor;
    var next = cursel.cursor;

    if (cursel.cursor.test_at(root, Editor.is_non_word_char, metrics)) {
        if (cursel.cursor.test_at(root, Editor.is_whitespace_or_eol, metrics)) {
            Editor.move_cursor_left_until(root, &prev, Editor.is_non_whitespace_at_cursor, metrics);
            Editor.move_cursor_right_until(root, &next, Editor.is_non_whitespace_at_cursor, metrics);
            prev.move_right(root, metrics) catch {};
        } else {
            while (prev.col > 0) {
                var left = prev;
                left.move_left(root, metrics) catch break;
                if (!left.test_at(root, is_punctuation_vim, metrics)) break;
                prev = left;
            }
            while (next.test_at(root, is_punctuation_vim, metrics)) next.move_right(root, metrics) catch break;
        }
    } else {
        Editor.move_cursor_left_until(root, &prev, is_word_boundary_left_vim, metrics);
        Editor.move_cursor_right_until(root, &next, is_word_boundary_right_vim, metrics);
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

    const sel = cursel.enable_selection();
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn select_inside_parentheses_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    try select_scope_textobject(root, cursel, metrics, "(", ")", .inside);
    inner_block_adjust(root, cursel, metrics);
}

fn select_around_parentheses_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "(", ")", .around);
}

fn select_inside_square_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    try select_scope_textobject(root, cursel, metrics, "[", "]", .inside);
    inner_block_adjust(root, cursel, metrics);
}

fn select_around_square_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "[", "]", .around);
}

fn select_inside_angle_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    try select_scope_textobject(root, cursel, metrics, "<", ">", .inside);
    inner_block_adjust(root, cursel, metrics);
}

fn select_around_angle_brackets_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    return try select_scope_textobject(root, cursel, metrics, "<", ">", .around);
}

fn select_inside_braces_textobject(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    try select_scope_textobject(root, cursel, metrics, "{", "}", .inside);
    inner_block_adjust(root, cursel, metrics);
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

fn inner_block_adjust(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) void {
    const sel = &(cursel.selection orelse return);
    if (sel.begin.row < sel.end.row and sel.begin.col >= root.line_width(sel.begin.row, metrics) catch 0)
        sel.begin = .{ .row = sel.begin.row + 1 };
    var first: Cursor = .{ .row = sel.end.row };
    move_cursor_first_non_blank(root, &first, metrics);
    if (sel.end.row > sel.begin.row and first.col == sel.end.col)
        sel.end = .{ .row = sel.end.row };
    if (sel.end.right_of(sel.begin) or sel.end.eql(sel.begin)) {} else sel.end = sel.begin;
    cursel.cursor = sel.end;
}

const InnerBlockRange = struct {
    textobject: *const fn (root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) anyerror!void,

    fn range(self: InnerBlockRange, root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) ?CutRange {
        var cursel: CurSel = .{ .cursor = cursor };
        self.textobject(root, &cursel, metrics) catch return null;
        var sel = cursel.selection orelse return null;
        if (sel.empty()) return null;
        const start = sel.begin;
        if (sel.end.col == 0 and sel.end.row > sel.begin.row) {
            var first: Cursor = .{ .row = sel.begin.row };
            move_cursor_first_non_blank(root, &first, metrics);
            if (sel.begin.col <= first.col) {
                sel.begin.col = 0;
                return .{ .sel = sel, .linewise = true, .start = start };
            }
            sel.end = .{ .row = sel.end.row - 1 };
            sel.end.move_end(root, metrics);
        }
        return .{ .sel = sel, .start = start };
    }
};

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

    const sel = cursel.enable_selection();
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

// exports for unittests
pub const test_internal = struct {
    pub const up = move_cursor_up_vim;
    pub const down = move_cursor_down_vim;
    pub const end = move_cursor_last_char_vim;
};
