const std = @import("std");
const Allocator = std.mem.Allocator;
const log = @import("log");
const tp = @import("thespian");
const location_history = @import("location_history");
const command = @import("command");
const cmd = command.executeName;

const tui = @import("../tui.zig");
const SessionContext = @import("SessionContext");
const Editor = @import("../editor.zig").Editor;
const CurSel = @import("../editor.zig").CurSel;
const Buffer = @import("Buffer");
const Cursor = Buffer.Cursor;
const Selection = Buffer.Selection;

const State = struct {
    commands: Commands = undefined,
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

fn enable_selection_normal(cursel: *CurSel) *Selection {
    return cursel.enable_selection();
}

fn enable_selection(cursel: *CurSel, root: Buffer.Root, metrics: Buffer.Metrics) *Selection {
    _ = root;
    _ = metrics;
    return cursel.enable_selection();
}

fn check_selection(cursel: *CurSel, root: Buffer.Root, metrics: Buffer.Metrics) void {
    _ = root;
    _ = metrics;
    cursel.check_selection();
}

// Helix calls a selection a range, with an anchor and a head. They map to
// Selection.begin (anchor) and Selection.end (head). Both are positions
// between characters, so a range is end-exclusive as in flow.
//
// A cursor in helix form keeps two rules that flow does not:
// - the range covers at least one grapheme, except at the end of the buffer.
//   In flow an empty selection means no selection.
// - cursel.cursor is on the cursor character: the grapheme before the head
//   of a forward range, or the head of a reversed range. In flow the cursor
//   is at the head.
// range_of reads a range in helix form from any cursor, and set_range writes
// one. Helix commands go through these two functions only.
const Movement = enum { move, extend };

const InsertEntry = enum { insert, append };

fn is_forward(sel: Selection) bool {
    return sel.end.right_of(sel.begin);
}

fn normalized(sel: Selection) Selection {
    var sel_ = sel;
    sel_.normalize();
    return sel_;
}

fn reversed(sel: Selection) Selection {
    var sel_ = sel;
    sel_.reverse();
    return sel_;
}

fn next_boundary(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) Cursor {
    var next = pos;
    next.move_right(root, metrics) catch {};
    return next;
}

fn prev_boundary(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) Cursor {
    var prev = pos;
    prev.move_left(root, metrics) catch {};
    return prev;
}

fn min_width_1(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) Selection {
    if (!sel.empty()) return sel;
    return .{ .begin = sel.begin, .end = next_boundary(root, sel.begin, metrics) };
}

fn range_of(root: Buffer.Root, cursel: *const CurSel, metrics: Buffer.Metrics) Selection {
    if (cursel.selection) |sel| if (!sel.empty()) return sel;
    return min_width_1(root, .from_cursor(&cursel.cursor), metrics);
}

fn cursor_char(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) Cursor {
    return if (is_forward(sel)) prev_boundary(root, sel.end, metrics) else sel.end;
}

fn set_range(root: Buffer.Root, cursel: *CurSel, sel: Selection, metrics: Buffer.Metrics) void {
    const sel_ = min_width_1(root, sel, metrics);
    cursel.selection = sel_;
    cursel.cursor = cursor_char(root, sel_, metrics);
    cursel.cursor.target = cursel.cursor.col;
}

fn put_cursor(root: Buffer.Root, sel: Selection, pos: Cursor, movement: Movement, metrics: Buffer.Metrics) Selection {
    if (movement == .move) return .from_cursor(&pos);
    const anchor = if (!sel.begin.right_of(sel.end) and sel.begin.right_of(pos))
        next_boundary(root, sel.begin, metrics)
    else if (sel.begin.right_of(sel.end) and !sel.begin.right_of(pos))
        prev_boundary(root, sel.begin, metrics)
    else
        sel.begin;
    return if (anchor.right_of(pos))
        .{ .begin = anchor, .end = pos }
    else
        .{ .begin = anchor, .end = next_boundary(root, pos, metrics) };
}

fn collapse(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) Selection {
    const pos = cursor_char(root, sel, metrics);
    return .from_cursor(&pos);
}

fn to_insert_before(sel: Selection) Selection {
    return reversed(normalized(sel));
}

fn to_insert_after(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) Selection {
    const sel_ = normalized(sel);
    return .{ .begin = sel_.begin, .end = next_boundary(root, sel_.end, metrics) };
}

fn from_insert(root: Buffer.Root, sel: Selection, entry: InsertEntry, metrics: Buffer.Metrics) Selection {
    if (entry != .append) return sel;
    const sel_ = normalized(sel);
    const end = if (is_forward(sel)) prev_boundary(root, sel_.end, metrics) else sel_.end;
    return .{ .begin = sel_.begin, .end = end };
}

fn repeat_of(ctx: command.Context) usize {
    var repeat: usize = 1;
    _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
    return @max(repeat, 1);
}

fn char_motion(ctx: command.Context, motion: Editor.cursor_operator_const, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const repeat = repeat_of(ctx);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        var pos = cursor_char(root, sel, ed.metrics);
        if (pos.eql(cursel.cursor)) pos.target = cursel.cursor.target;
        for (0..repeat) |_| motion(root, &pos, ed.metrics) catch break;
        set_range(root, cursel, put_cursor(root, sel, pos, movement, ed.metrics), ed.metrics);
        cursel.cursor.target = pos.target;
    };
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

const SelectionMotion = *const fn (root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) error{Stop}!Selection;

fn range_motion(ctx: command.Context, motion: SelectionMotion, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const repeat = repeat_of(ctx);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        var moved = sel;
        for (0..repeat) |_| moved = motion(root, moved, ed.metrics) catch break;
        set_range(root, cursel, switch (movement) {
            .move => moved,
            .extend => put_cursor(root, sel, cursor_char(root, moved, ed.metrics), .extend, ed.metrics),
        }, ed.metrics);
    };
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

fn object_selection(ctx: command.Context, object: SelectionMotion) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
        set_range(root, cursel, try object(root, range_of(root, cursel, ed.metrics), ed.metrics), ed.metrics);
    ed.collapse_cursors();
    ed.clamp(ctx.now);
}

const SelectionEdit = *const fn (ed: *Editor, root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root;

fn range_edit(ctx: command.Context, edit: SelectionEdit) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        root = try edit(ed, root, cursel, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
}

fn search_helix(ctx: command.Context, direction: enum { forward, backward }) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const primary = ed.get_primary();
    const sel = range_of(root, primary, ed.metrics);
    switch (direction) {
        .forward => {
            primary.cursor = normalized(sel).end;
            try ed.goto_next_match(ctx);
        },
        .backward => {
            primary.cursor = normalized(sel).begin;
            try ed.goto_prev_match(ctx);
        },
    }
    const found = ed.get_primary();
    const match = normalized(found.selection orelse return);
    set_range(root, found, if (is_forward(sel)) match else reversed(match), ed.metrics);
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
    pos.target = pos.col;
    return pos;
}

fn flip_range(_: Buffer.Root, sel: Selection, _: Buffer.Metrics) error{Stop}!Selection {
    return reversed(sel);
}

fn forward_range(_: Buffer.Root, sel: Selection, _: Buffer.Metrics) error{Stop}!Selection {
    return normalized(sel);
}

fn collapse_range(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) error{Stop}!Selection {
    return collapse(root, sel, metrics);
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
    pub const w_meta: Meta = .{ .description = "w (save)" };

    pub fn @"w!"(_: *void, ctx: Ctx) Result {
        try cmd("force_save_file", ctx);
    }
    pub const @"w!_meta": Meta = .{ .description = "w! (write/save file, overwriting external changes)" };

    pub fn q(_: *void, ctx: Ctx) Result {
        try cmd("quit", ctx);
    }
    pub const q_meta: Meta = .{ .description = "q (quit)" };

    pub fn qa(_: *void, ctx: Ctx) Result {
        try cmd("quit", ctx);
    }
    pub const qa_meta: Meta = .{ .description = "qa (close all)" };

    pub fn @"q!"(_: *void, ctx: Ctx) Result {
        try cmd("quit_without_saving", ctx);
    }
    pub const @"q!_meta": Meta = .{ .description = "q! (quit without saving)" };

    pub fn @"qa!"(_: *void, ctx: Ctx) Result {
        try cmd("quit_without_saving", ctx);
    }
    pub const @"qa!_meta": Meta = .{ .description = "qa! (quit without saving)" };

    pub fn wq(_: *void, _: Ctx) Result {
        try cmd("save_file", .fmt(.{ "then", .{ "quit", .{} } }));
    }
    pub const wq_meta: Meta = .{ .description = "wq (write/save file and quit)" };

    pub fn @"x!"(_: *void, _: Ctx) Result {
        try cmd("force_save_file", .fmt(.{ "then", .{ "quit_without_saving", .{} } }));
    }
    pub const @"x!_meta": Meta = .{ .description = "x! (write/save file and exit, ignoring other unsaved changes)" };

    pub fn x(_: *void, _: Ctx) Result {
        try cmd("save_file", .fmt(.{ "then", .{ "quit", .{} } }));
    }
    pub const x_meta: Meta = .{ .description = "x (write/save file and quit)" };

    pub fn wa(_: *void, _: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.save_all(.{}) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }
    pub const wa_meta: Meta = .{ .description = "wa (save all)" };

    pub fn xa(_: *void, _: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.save_all(.{ .then = .{ .bytes = tp.message.fmt(.{ "cmd", "quit", .{} }).buf } }) catch |e|
                return tp.exit_error(e, @errorReturnTrace());
    }
    pub const xa_meta: Meta = .{ .description = "xa (write all and quit)" };

    pub fn @"xa!"(_: *void, ctx: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.save_all(.{ .then = .{ .bytes = tp.message.fmt(.{ "cmd", "quit_without_saving", .{} }).buf }, .then_on_error = true }) catch
                try cmd("quit_without_saving", .empty_from(ctx));
    }
    pub const @"xa!_meta": Meta = .{ .description = "xa! (write all and exit, ignoring other unsaved changes)" };

    pub fn wqa(_: *void, ctx: Ctx) Result {
        const bm = tui.get_buffer_manager() orelse return cmd("quit", .empty_from(ctx));
        bm.save_all(.{ .then = .{ .bytes = tp.message.fmt(.{ "cmd", "quit", .{} }).buf } }) catch |e|
            return tp.exit_error(e, @errorReturnTrace());
    }
    pub const wqa_meta: Meta = .{ .description = "wqa (write all and quit)" };

    pub fn @"wqa!"(_: *void, ctx: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.save_all(.{ .then = .{ .bytes = tp.message.fmt(.{ "cmd", "quit_without_saving", .{} }).buf }, .then_on_error = true }) catch
                try cmd("quit_without_saving", .empty_from(ctx));
    }
    pub const @"wqa!_meta": Meta = .{ .description = "wqa! (write all and exit, ignoring unsaved changes)" };

    pub fn rl(_: *void, ctx: Ctx) Result {
        try cmd("reload_file", .empty_from(ctx));
    }
    pub const rl_meta: Meta = .{ .description = "rl (reload current file)" };

    pub fn rla(_: *void, _: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.reload_all() catch |e| return tp.exit_error(e, @errorReturnTrace());
    }
    pub const rla_meta: Meta = .{ .description = "rla (reload all files)" };

    pub fn o(_: *void, ctx: Ctx) Result {
        try cmd("open_file", .empty_from(ctx));
    }
    pub const o_meta: Meta = .{ .description = "o (open file)" };

    pub fn @"wq!"(_: *void, ctx: Ctx) Result {
        cmd("force_save_file", .empty_from(ctx)) catch {};
        try cmd("quit_without_saving", .empty_from(ctx));
    }
    pub const @"wq!_meta": Meta = .{ .description = "wq! (write/save file and quit without saving)" };

    pub fn n(_: *void, ctx: Ctx) Result {
        try cmd("create_new_file", .empty_from(ctx));
    }
    pub const n_meta: Meta = .{ .description = "n (Create new buffer/tab)" };

    pub fn bn(_: *void, ctx: Ctx) Result {
        try cmd("next_tab", .empty_from(ctx));
    }
    pub const bn_meta: Meta = .{ .description = "bn (Next buffer/tab)" };

    pub fn bp(_: *void, ctx: Ctx) Result {
        try cmd("previous_tab", .empty_from(ctx));
    }
    pub const bp_meta: Meta = .{ .description = "bp (Previous buffer/tab)" };

    pub fn bc(_: *void, ctx: Ctx) Result {
        try cmd("delete_buffer", .empty_from(ctx));
    }
    pub const bc_meta: Meta = .{ .description = "bc (Close buffer/tab)" };

    pub fn @"bc!"(_: *void, ctx: Ctx) Result {
        try cmd("close_file_without_saving", .empty_from(ctx));
    }
    pub const @"bc!_meta": Meta = .{ .description = "bc! (Close buffer/tab, ignoring changes)" };

    pub fn wbc(_: *void, _: Ctx) Result {
        try cmd("save_file", .fmt(.{ "then", .{ "delete_buffer", .{} } }));
    }
    pub const wbc_meta: Meta = .{ .description = "wbc (write/save file and close buffer/tab)" };

    pub fn @"wbc!"(_: *void, _: Ctx) Result {
        try cmd("force_save_file", .fmt(.{ "then", .{ "delete_buffer", .{} } }));
    }
    pub const @"wbc!_meta": Meta = .{ .description = "wbc! (write/save file, overwriting external changes, and close buffer/tab)" };

    pub fn @"bco!"(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        if (tui.get_buffer_manager()) |bm| {
            if (mv.get_active_buffer()) |buffer| try bm.delete_others(buffer);
        }
    }
    pub const @"bco!_meta": Meta = .{ .description = "bco! (Close other buffers/tabs, discarding changes)" };

    pub fn bco(_: *void, ctx: Ctx) Result {
        const logger = log.logger("helix-mode");
        defer logger.deinit();
        const mv = tui.mainview() orelse return;
        const bm = tui.get_buffer_manager() orelse return;
        if (mv.get_active_buffer()) |buffer| {
            const remaining = try bm.close_others(buffer);
            const deleted = try bm.list_deleted_on_disk(bm.allocator, buffer);
            defer bm.allocator.free(deleted);
            if (remaining > deleted.len) {
                logger.print("{} unsaved buffer(s) remaining", .{remaining - deleted.len});
                try cmd("next_tab", .empty_from(ctx));
            }
            if (deleted.len > 0) try mv.confirm_close_deleted_buffers(deleted, .save_and_close);
        }
    }
    pub const bco_meta: Meta = .{ .description = "bco (Close other buffers/tabs)" };

    pub fn save_selection(_: *void, _: Ctx) Result {
        const logger = log.logger("helix-mode");
        defer logger.deinit();
        logger.print("saved location", .{});
        const mv = tui.mainview() orelse return;
        const file_path = mv.get_active_file_path() orelse return;
        const primary = (mv.get_active_editor() orelse return).get_primary();
        const sel: ?location_history.Selection = if (primary.selection) |sel| .{
            .begin = .{ .row = sel.begin.row, .col = sel.begin.col },
            .end = .{ .row = sel.end.row, .col = sel.end.col },
        } else null;
        mv.location_history_.update(file_path, .{
            .row = primary.cursor.row + 1,
            .col = primary.cursor.col + 1,
        }, sel);
    }
    pub const save_selection_meta: Meta = .{ .description = "Save current selection to location history" };

    pub fn split_selection_on_newline(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const cursels = try ed.cursels.toOwnedSlice(ed.allocator);
        defer ed.allocator.free(cursels);
        for (cursels) |*cursel_| if (cursel_.*) |*cursel| {
            try add_cursors_to_cursel_line_ends_helix(ed, root, cursel);
        };
        ed.clamp(ctx.now);
    }
    pub const split_selection_on_newline_meta: Meta = .{ .description = "Add cursor to each line in selection helix" };

    pub fn match_brackets(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;
        try ed.with_cursels_const_once_arg(root, &match_bracket, ctx);
        ed.clamp(ctx.now);
    }
    pub const match_brackets_meta: Meta = .{ .description = "Go to matching bracket" };

    pub fn extend_line_below(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();

        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                const sel = enable_selection_normal(cursel);
                sel.normalize();

                try Editor.move_cursor_begin(root, &sel.begin, ed.metrics);
                try Editor.move_cursor_end(root, &sel.end, ed.metrics);
                try Editor.move_cursor_right(root, &sel.end, ed.metrics);
                cursel.cursor = sel.end;
            };
        }

        ed.clamp(ctx.now);
    }
    pub const extend_line_below_meta: Meta = .{ .arguments = &.{.integer}, .description = "Select current line, if already selected, extend to next line" };

    pub fn move_next_word_start(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_word_right_helix);
    }
    pub const move_next_word_start_meta: Meta = .{ .description = "Move next word start", .arguments = &.{.integer} };

    pub fn extend_next_word_start(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_word_right_helix);
    }
    pub const extend_next_word_start_meta: Meta = .{ .description = "Extend next word start", .arguments = &.{.integer} };

    pub fn goto_line_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        var line: usize = 0;
        _ = ctx.args.match(.{tp.extract(&line)}) catch false;
        const root = ed.buf_root() catch return;
        const primary = ed.get_primary();
        try primary.cursor.move_to(root, line -| 1, primary.cursor.col, ed.metrics);
        ed.clamp(ctx.now);
        try ed.send_editor_jump_destination();
    }
    pub const goto_line_helix_meta: Meta = .{ .description = "Go to line (helix)", .arguments = &.{.integer} };

    pub fn select_to_line_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try ed.send_editor_jump_source();
        const root = ed.buf_root() catch return;
        ed.with_selections_const_arg(root, move_cursor_to_line_helix, ctx) catch {};
        ed.clamp(ctx.now);
        try ed.send_editor_jump_destination();
    }
    pub const select_to_line_helix_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_next_long_word_start(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_long_word_right);
    }
    pub const move_next_long_word_start_meta: Meta = .{ .description = "Move next long word start", .arguments = &.{.integer} };

    pub fn extend_next_long_word_start(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_long_word_right);
    }
    pub const extend_next_long_word_start_meta: Meta = .{ .description = "Extend next long word start", .arguments = &.{.integer} };

    pub fn move_prev_word_start(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_word_left_helix);
    }
    pub const move_prev_word_start_meta: Meta = .{ .description = "Move previous word start", .arguments = &.{.integer} };

    pub fn extend_prev_word_start(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_word_left_helix);
    }
    pub const extend_prev_word_start_meta: Meta = .{ .description = "Extend previous word start", .arguments = &.{.integer} };

    pub fn move_prev_long_word_start(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_long_word_left);
    }
    pub const move_prev_long_word_start_meta: Meta = .{ .description = "Move previous long word start", .arguments = &.{.integer} };

    pub fn extend_prev_long_word_start(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_long_word_left);
    }
    pub const extend_prev_long_word_start_meta: Meta = .{ .description = "Extend previous word start", .arguments = &.{.integer} };

    pub fn move_next_word_end(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_word_right_end_helix);
    }
    pub const move_next_word_end_meta: Meta = .{ .description = "Move next word end", .arguments = &.{.integer} };

    pub fn extend_next_word_end(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_word_right_end_helix);
    }
    pub const extend_next_word_end_meta: Meta = .{ .description = "Extend next word end", .arguments = &.{.integer} };

    pub fn move_next_long_word_end(_: *void, ctx: Ctx) Result {
        try move_to_word(ctx, move_cursor_long_word_right_end);
    }
    pub const move_next_long_word_end_meta: Meta = .{ .description = "Move next long word end", .arguments = &.{.integer} };

    pub fn extend_next_long_word_end(_: *void, ctx: Ctx) Result {
        try extend_to_word(ctx, move_cursor_long_word_right_end);
    }
    pub const extend_next_long_word_end_meta: Meta = .{ .description = "Extend next long word end", .arguments = &.{.integer} };

    pub fn cut_forward_internal_inclusive(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const b = try ed.buf_for_update();
        tui.clipboard().start_group();
        const root = try ed.cut_to(move_noop, b.root);
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
    }
    pub const cut_forward_internal_inclusive_meta: Meta = .{ .description = "Cut next character to internal clipboard (inclusive)" };

    pub fn select_right_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();

        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                const sel = enable_selection(cursel, root, ed.metrics);

                // handling left to right transition
                const sel_begin: i32 = @intCast(sel.begin.col);
                const sel_end: i32 = @intCast(sel.end.col);
                if ((sel_begin - sel_end) == 1 and sel.begin.row == sel.end.row) {
                    try Editor.move_cursor_right(root, &sel.end, ed.metrics);
                    sel.begin.col -= 1;
                }

                try Editor.move_cursor_right(root, &sel.end, ed.metrics);
                cursel.cursor = sel.end;
                check_selection(cursel, root, ed.metrics);
            };
        }
        ed.clamp(ctx.now);
    }
    pub const select_right_helix_meta: Meta = .{ .description = "Select right", .arguments = &.{.integer} };

    pub fn select_left_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();

        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                if (cursel.selection == null) {
                    cursel.selection = Selection.from_cursor(&cursel.cursor);
                    try cursel.selection.?.begin.move_right(root, ed.metrics);
                }
                if (cursel.selection) |*sel| {
                    try Editor.move_cursor_left(root, &sel.end, ed.metrics);
                    cursel.cursor = sel.end;

                    if (sel.begin.col == sel.end.col and sel.begin.row == sel.end.row) {
                        try sel.begin.move_right(root, ed.metrics);
                        try Editor.move_cursor_left(root, &sel.end, ed.metrics);
                        cursel.cursor = sel.end;
                    }
                }

                check_selection(cursel, root, ed.metrics);
            };
        }
        ed.clamp(ctx.now);
    }
    pub const select_left_helix_meta: Meta = .{ .description = "Select left", .arguments = &.{.integer} };

    pub fn select_to_char_left_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &select_cursel_to_char_left_helix);
    }
    pub const select_to_char_left_helix_meta: Meta = .{ .description = "Select to char left" };

    pub fn select_till_char_left_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &select_cursel_till_char_left_helix);
    }
    pub const select_till_char_left_helix_meta: Meta = .{ .description = "Select until char left" };

    pub fn extend_to_char_left_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &extend_cursel_to_char_left_helix);
    }
    pub const extend_to_char_left_helix_meta: Meta = .{ .description = "Extend Selection to char left" };

    pub fn extend_till_char_left_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &extend_cursel_till_char_left_helix);
    }
    pub const extend_till_char_left_helix_meta: Meta = .{ .description = "Extend Selection until char left" };

    pub fn select_till_char_right_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &select_cursel_till_char_right_helix);
    }
    pub const select_till_char_right_helix_meta: Meta = .{ .description = "Select until char right" };

    pub fn select_to_char_right_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &select_cursel_to_char_right_helix);
    }
    pub const select_to_char_right_helix_meta: Meta = .{ .description = "Select to char right" };

    pub fn extend_till_char_right_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &extend_cursel_till_char_right_helix);
    }
    pub const extend_till_char_right_helix_meta: Meta = .{ .description = "Extend Selection until char right" };

    pub fn extend_to_char_right_helix(_: *void, ctx: Ctx) Result {
        try to_char_helix(ctx, &extend_cursel_to_char_right_helix);
    }
    pub const extend_to_char_right_helix_meta: Meta = .{ .description = "Extend Selection to char right" };

    pub fn select_textobject_inner(_: *void, ctx: Ctx) Result {
        try select_textobject(ctx, .inside);
    }
    pub const select_textobject_inner_meta: Meta = .{ .description = "select inside object helix" };

    pub fn surround_add(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const b = try ed.buf_for_update();
        const root = try ed.with_cursels_mut_once_arg(b.root, surround_cursel_add, b.allocator, ctx);
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
        ed.need_render();
    }
    pub const surround_add_meta: Meta = .{ .description = "surround add" };

    pub fn select_textobject_around(_: *void, ctx: Ctx) Result {
        try select_textobject(ctx, .around);
    }
    pub const select_textobject_around_meta: Meta = .{ .description = "select around object helix" };

    pub fn copy_helix(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = ed.buf_root() catch return;

        const clipboard = tui.clipboard();
        clipboard.start_group();

        var count: usize = 0;
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = normalized(range_of(root, cursel, ed.metrics));
            if (sel.empty()) continue;
            clipboard.add_chunk(try Editor.copy_selection(root, sel, clipboard.allocator, ed.metrics));
            count += 1;
        };

        ed.logger.print("copy: {d} selections", .{count});
    }
    pub const copy_helix_meta: Meta = .{ .description = "Copy selection to clipboard (helix)" };

    pub fn paste_after(_: *void, ctx: Ctx) Result {
        try paste_helix(ctx, insert_after);
    }
    pub const paste_after_meta: Meta = .{ .description = "Paste from clipboard after selection" };

    pub fn replace_selections_with_clipboard(_: *void, ctx: Ctx) Result {
        try paste_helix(ctx, insert_replace_selection);
    }
    pub const replace_selections_with_clipboard_meta: Meta = .{ .description = "Replace selection from clipboard" };

    pub fn paste_clipboard_before(_: *void, ctx: Ctx) Result {
        try paste_helix(ctx, insert_before);
    }
    pub const paste_clipboard_before_meta: Meta = .{ .description = "Paste from clipboard before selection" };

    pub fn replace_with_character_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const b = try ed.buf_for_update();
        const root = try ed.with_cursels_mut_once_arg(b.root, replace_cursel_with_character, b.allocator, ctx);
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
        ed.need_render();
    }
    pub const replace_with_character_helix_meta: Meta = .{ .description = "Replace with character" };

    pub fn keep_primary_selection(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const primary = ed.get_primary().*;
        ed.cancel_all_selections();
        ed.cancel_all_matches();
        ed.get_primary().* = primary;
    }
    pub const keep_primary_selection_meta: Meta = .{};

    pub fn flip_selections(_: *void, ctx: Ctx) Result {
        try object_selection(ctx, flip_range);
    }
    pub const flip_selections_meta: Meta = .{ .description = "Flip selection cursor and anchor" };

    pub fn ensure_selections_forward(_: *void, ctx: Ctx) Result {
        try object_selection(ctx, forward_range);
    }
    pub const ensure_selections_forward_meta: Meta = .{ .description = "Ensure all selections face forward" };

    pub fn collapse_selections(_: *void, ctx: Ctx) Result {
        try object_selection(ctx, collapse_range);
    }
    pub const collapse_selections_meta: Meta = .{ .description = "Collapse selection onto a single cursor" };

    pub fn mouse_click_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const click = try mouse_args(ctx);
        try ed.primary_click(click.y, click.x, .{ .alt_click = click.alt_click, .jump = click.jump });
        if (click.jump) return;
        const root = try ed.buf_root();
        const primary = ed.get_primary();
        set_range(root, primary, range_of(root, primary, ed.metrics), ed.metrics);
    }
    pub const mouse_click_helix_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_click_extend_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const click = try mouse_args(ctx);
        if (click.alt_click or click.jump) return mouse_click_helix(undefined, ctx);
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, click) orelse return;
        const sel = range_of(root, ed.get_primary(), ed.metrics);
        ed.cancel_all_selections();
        set_range(root, ed.get_primary(), put_cursor(root, sel, pos, .extend, ed.metrics), ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_click_extend_helix_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_double_click_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, try mouse_args(ctx)) orelse return;
        var word: CurSel = .{ .cursor = pos };
        select_inner_word(root, &word, ed.metrics) catch {};
        ed.cancel_all_selections();
        set_range(root, ed.get_primary(), normalized(word.selection orelse .from_cursor(&pos)), ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_double_click_helix_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_triple_click_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, try mouse_args(ctx)) orelse return;
        var line: Selection = .from_cursor(&pos);
        line.begin.move_begin();
        line.end.move_end(root, ed.metrics);
        line.end.move_right(root, ed.metrics) catch {};
        ed.cancel_all_selections();
        set_range(root, ed.get_primary(), line, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_triple_click_helix_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn mouse_drag_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const drag = try mouse_args(ctx);
        const root = try ed.buf_root();
        const pos = mouse_pos(ed, root, .{ .y = @max(drag.y, 0), .x = @max(drag.x, 0) }) orelse return;
        const primary = ed.get_primary();
        set_range(root, primary, put_cursor(root, range_of(root, primary, ed.metrics), pos, .extend, ed.metrics), ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const mouse_drag_helix_meta: Meta = .{ .arguments = &.{ .integer, .integer, .boolean, .boolean } };

    pub fn focus_selection_helix(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const primary = ed.get_primary();
        const sel = normalized(primary.selection orelse return);
        set_range(root, primary, if (primary.cursor.eql(sel.begin)) reversed(sel) else sel, ed.metrics);
    }
    pub const focus_selection_helix_meta: Meta = .{};

    pub fn search_next_helix(_: *void, ctx: Ctx) Result {
        try search_helix(ctx, .forward);
    }
    pub const search_next_helix_meta: Meta = .{ .description = "Select next search match" };

    pub fn search_prev_helix(_: *void, ctx: Ctx) Result {
        try search_helix(ctx, .backward);
    }
    pub const search_prev_helix_meta: Meta = .{ .description = "Select previous search match" };

    pub fn search_selection(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const sel = ed.get_primary().selection orelse {
            ed.logger.print("no selection", .{});
            return;
        };
        const query = try ed.get_selection(sel, ed.allocator);
        defer ed.allocator.free(query);
        ed.match_type = .find;
        ed.set_last_find_query(query, .find, .exact);
        ed.logger.print("set find register to '{s}'", .{query});
    }
    pub const search_selection_meta: Meta = .{};

    pub fn add_next_match_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (ed.matches.items.len == 0)
            try ed.repeat_last_find(null, ctx);
        try ed.add_cursor_next_match(.empty_from(ctx));
    }
    pub const add_next_match_helix_meta: Meta = .{};

    pub fn switch_to_lowercase(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const b = try ed.buf_for_update();
        const root = try ed.with_cursels_mut_once_arg(b.root, switch_to_lowercase_cursel, b.allocator, ctx);
        try ed.update_buf(root, ctx.now);
        ed.clamp(ctx.now);
        ed.need_render();
    }
    pub const switch_to_lowercase_meta: Meta = .{ .description = "Switch to lowercase" };
};

fn match_bracket(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var symbol: []const u8 = undefined;
    const mode: enum { helix_sel_mode, helix_nor_mode } = if ((ctx.args.match(.{tp.extract(&symbol)}) catch false) and
        std.mem.eql(u8, @tagName(.helix_sel_mode), symbol)) .helix_sel_mode else .helix_nor_mode;

    if (mode == .helix_sel_mode) {
        const begin: Cursor = if (cursel.selection) |sel| sel.begin else cursel.*.cursor;
        if (cursel.*.selection) |*sel| {
            const row, const col = Editor.match_bracket(root, cursel.*.cursor, metrics) catch blk: {
                // Selection in hx mode requires to move to the left to begin manipulation
                try cursel.*.cursor.move_left(root, metrics);
                break :blk try Editor.match_bracket(root, cursel.*.cursor, metrics);
            };
            cursel.*.cursor.row = row;
            cursel.*.cursor.col = col;
            sel.end = cursel.*.cursor;

            //Then to include the whole selection, requires to extend to the right
            if (sel.is_reversed()) {
                try sel.begin.move_right(root, metrics);
            } else {
                try cursel.*.cursor.move_right(root, metrics);
                try sel.end.move_right(root, metrics);
            }
        } else {
            cursel.*.selection = Selection.from_cursor(&begin);
            cursel.*.selection.?.end = cursel.*.cursor;
        }
    } else {
        const row, const col = try Editor.match_bracket(root, cursel.*.cursor, metrics);
        cursel.*.cursor.row = row;
        cursel.*.cursor.col = col;
        cursel.*.selection = null;
    }
}

fn move_to_word(ctx: command.Context, move: Editor.cursor_operator_const) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();

    // NOR mode moves n words selecting the last one
    var repeat: usize = 0;
    _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
    if (repeat > 1) ed.with_cursors_const_repeat(root, move, .fmt(.{repeat - 1})) catch {};

    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        cursel.selection = null;
    };
    ed.with_selections_const_repeat(root, move, .fmt(.{1})) catch {};
    ed.clamp(ctx.now);
}

fn extend_to_word(ctx: command.Context, move: Editor.cursor_operator_const) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();

    ed.with_selections_const_repeat(root, move, ctx) catch {};
    ed.clamp(ctx.now);
}

fn to_char_helix(ctx: command.Context, move: Editor.cursel_operator_mut_once_arg) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = ed.buf_root() catch return;
    try ed.with_cursels_const_once_arg(root, move, ctx);
    ed.clamp(ctx.now);
}

fn select_inner_word(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    if (!cursel.cursor.test_at(root, Editor.is_word_char, metrics)) return;
    var prev = cursel.cursor;
    var next = cursel.cursor;
    Editor.move_cursor_left_until(root, &prev, Editor.is_word_boundary_left, metrics);
    Editor.move_cursor_right_until(root, &next, Editor.is_word_boundary_right, metrics);
    try next.move_right(root, metrics);
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn select_inner_long_word(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    if (cursel.cursor.test_at(root, Editor.is_whitespace, metrics)) return;
    var prev = cursel.cursor;
    var next = cursel.cursor;
    Editor.move_cursor_left_until(root, &prev, is_long_word_boundary_left, metrics);
    Editor.move_cursor_right_until(root, &next, is_long_word_boundary_right, metrics);
    try next.move_right(root, metrics);
    const sel = cursel.enable_selection();
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

const TextobjectScope = enum { inside, around };

const CurselOperatorConst = *const fn (root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void;

fn textobject_for(scope: TextobjectScope, action: []const u8) ?CurselOperatorConst {
    if (std.mem.eql(u8, action, "w")) return switch (scope) {
        .inside => select_inner_word,
        .around => select_around_word,
    };
    if (std.mem.eql(u8, action, "W")) return switch (scope) {
        .inside => select_inner_long_word,
        .around => select_around_long_word,
    };
    return null;
}

fn select_textobject(ctx: command.Context, scope: TextobjectScope) command.Result {
    var action: []const u8 = "";
    if (!try ctx.args.match(.{tp.extract(&action)})) return error.Stop;
    const op = textobject_for(scope, action) orelse return;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = ed.buf_root() catch return;
    try ed.with_cursels_const(root, op, ed.metrics);
    ed.clamp(ctx.now);
}

fn is_tab_or_space(c: []const u8) bool {
    return (c[0] == ' ') or (c[0] == '\t');
}

fn is_tab_or_espace_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return cursor.test_at(root, is_tab_or_space, metrics);
}
fn is_not_tab_or_espace_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return !cursor.test_at(root, is_tab_or_space, metrics);
}

fn select_around_word(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    if (!cursel.cursor.test_at(root, Editor.is_word_char, metrics)) return;
    var expander = cursel.*;
    try select_inner_word(root, &expander, metrics);
    const sel_e = enable_selection(&expander, root, metrics);
    var prev = sel_e.begin;
    var next = sel_e.end;
    if (next.test_at(root, is_tab_or_space, metrics)) {
        Editor.move_cursor_right_until(root, &next, is_not_tab_or_espace_at_cursor, metrics);
    } else {
        next = sel_e.end;
        prev.move_left(root, metrics) catch {};
        if (prev.test_at(root, is_tab_or_space, metrics)) {
            Editor.move_cursor_left_until(root, &prev, is_not_tab_or_espace_at_cursor, metrics);
            prev.move_right(root, metrics) catch {};
        } else {
            prev = sel_e.begin;
        }
    }
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn select_around_long_word(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
    if (cursel.cursor.test_at(root, Editor.is_whitespace, metrics)) return;
    var expander = cursel.*;
    try select_inner_long_word(root, &expander, metrics);
    const sel_e = expander.enable_selection();
    var prev = sel_e.begin;
    var next = sel_e.end;
    if (next.test_at(root, is_tab_or_space, metrics)) {
        Editor.move_cursor_right_until(root, &next, is_not_tab_or_espace_at_cursor, metrics);
    } else {
        next = sel_e.end;
        prev.move_left(root, metrics) catch {};
        if (prev.test_at(root, is_tab_or_space, metrics)) {
            Editor.move_cursor_left_until(root, &prev, is_not_tab_or_espace_at_cursor, metrics);
            prev.move_right(root, metrics) catch {};
        } else {
            prev = sel_e.begin;
        }
    }
    const sel = cursel.enable_selection();
    sel.begin = prev;
    sel.end = next;
    cursel.*.cursor = next;
}

fn select_cursel_to_char_left_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    var begin = cursel.*.cursor;
    move_cursor_to_char_left_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    // Character found, selecting
    Editor.move_cursor_right(root, &begin, metrics) catch {
        //At end of file, it's ok
    };
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn extend_cursel_to_char_left_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = if (cursel.*.selection) |sel| sel.end else cursel.*.cursor;
    move_cursor_to_char_left_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    if (sel.empty())
        sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn select_cursel_till_char_left_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    var begin = cursel.*.cursor;
    move_cursor_till_char_left_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    // Character found, selecting
    Editor.move_cursor_right(root, &begin, metrics) catch {
        //At end of file, it's ok
    };
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn extend_cursel_till_char_left_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = if (cursel.*.selection) |sel| sel.end else cursel.*.cursor;
    move_cursor_till_char_left_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    if (sel.empty())
        sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn select_cursel_till_char_right_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = cursel.*.cursor;
    move_cursor_to_char_right_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn extend_cursel_till_char_right_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = cursel.*.cursor;
    move_cursor_to_char_right_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    if (sel.empty())
        sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn select_cursel_to_char_right_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = cursel.*.cursor;
    move_cursor_to_char_right_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    Editor.move_cursor_right(root, &moving_cursor, metrics) catch {
        // We might be at end of file
    };
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn extend_cursel_to_char_right_helix(root: Buffer.Root, cursel: *CurSel, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var moving_cursor: Cursor = cursel.*.cursor;
    const begin = cursel.*.cursor;
    move_cursor_to_char_right_beyond_eol(root, &moving_cursor, metrics, ctx) catch return;

    //Character found, selecting
    Editor.move_cursor_right(root, &moving_cursor, metrics) catch {
        // We might be at end of file
    };
    moving_cursor.target = moving_cursor.col;
    const sel = enable_selection(cursel, root, metrics);
    if (sel.empty())
        sel.begin = begin;
    sel.end = moving_cursor;
    cursel.cursor = moving_cursor;
}

fn move_cursor_find_egc_beyond_eol(root: Buffer.Root, cursor: *Cursor, ctx: command.Context, metrics: Buffer.Metrics, move: find_char_function) error{Stop}!void {
    move(root, cursor, metrics, ctx);
}

fn is_word_boundary_left_helix(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_left(root, metrics) catch return true;
    if (Editor.is_whitespace_at_cursor(root, &next, metrics)) return true;
    return Editor.is_non_word_char_at_cursor(root, cursor, metrics) != Editor.is_non_word_char_at_cursor(root, &next, metrics);
}

fn is_word_boundary_right_helix(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_right(root, metrics) catch return true;
    if (Editor.is_whitespace_at_cursor(root, &next, metrics)) return true;
    return Editor.is_non_word_char_at_cursor(root, cursor, metrics) != Editor.is_non_word_char_at_cursor(root, &next, metrics);
}

fn move_cursor_word_right_helix(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try cursor.move_right(root, metrics);
    Editor.move_cursor_right_until(root, cursor, is_word_boundary_left_helix, metrics);
}

fn move_cursor_to_line_helix(root: Buffer.Root, cursor: *Cursor, ctx: command.Context, metrics: Buffer.Metrics) error{Stop}!void {
    var line: usize = 0;
    _ = ctx.args.match(.{tp.extract(&line)}) catch false;
    try cursor.move_to(root, line -| 1, cursor.col, metrics);
}

fn move_cursor_word_left_helix(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try Editor.move_cursor_left(root, cursor, metrics);

    // Consume " "
    while (Editor.is_whitespace_at_cursor(root, cursor, metrics)) {
        try Editor.move_cursor_left(root, cursor, metrics);
    }

    var next = cursor.*;
    next.move_left(root, metrics) catch return;
    var next_next = next;
    next_next.move_left(root, metrics) catch return;

    const cur = next.test_at(root, Editor.is_non_word_char, metrics);
    const nxt = next_next.test_at(root, Editor.is_non_word_char, metrics);
    if (cur != nxt) {
        try Editor.move_cursor_left(root, cursor, metrics);
        return;
    } else {
        try move_cursor_word_left_helix(root, cursor, metrics);
    }
}

fn replace_cursel_with_character(ed: *Editor, root: Buffer.Root, cursel: *CurSel, allocator: Allocator, ctx: command.Context) error{Stop}!Buffer.Root {
    var egc: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
        return error.Stop;

    const saved = cursel.*;
    defer cursel.* = saved;

    const selection = enable_selection(cursel, root, ed.metrics);
    selection.normalize();

    var sel_length: usize = 1;
    _ = root.get_range(selection.*, null, null, &sel_length, ed.metrics) catch return error.Stop;

    var sfa_buf: [4096]u8 = undefined;
    var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, ed.allocator);
    const sfa_allocator = sfa.allocator();

    const total_length = sel_length * egc.len;
    const replacement = sfa_allocator.alloc(u8, total_length) catch return error.Stop;
    defer sfa_allocator.free(replacement);

    for (0..sel_length) |i|
        @memcpy(replacement[i * egc.len .. (i + 1) * egc.len], egc);
    return insert_replace_selection(ed, root, cursel, replacement, allocator) catch return error.Stop;
}

fn find_open_close_pair(bracket: []const u8) struct { left: []const u8, right: []const u8 } {
    for (Buffer.unicode.open_close_pairs) |pair| {
        if (std.mem.eql(u8, bracket, pair[0]) or std.mem.eql(u8, bracket, pair[1])) {
            return .{ .left = pair[0], .right = pair[1] };
        }
    }
    return .{ .left = bracket, .right = bracket };
}

fn surround_cursel_add(ed: *Editor, root: Buffer.Root, cursel: *CurSel, allocator: Allocator, ctx: command.Context) error{Stop}!Buffer.Root {
    var encloser: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&encloser)}) catch return error.Stop))
        return error.Stop;

    const enclose_pair = find_open_close_pair(encloser);
    check_selection(cursel, root, ed.metrics);

    const sel = enable_selection(cursel, root, ed.metrics);
    const root_, const enclosed, const nudges = try surround_add(root, sel.*, enclose_pair.left, enclose_pair.right, allocator, ed.metrics);
    cursel.selection = enclosed;
    for (nudges) |nudge| ed.nudge_insert(nudge, cursel, encloser.len);

    if (enclosed.end.right_of(enclosed.begin)) {
        try cursel.*.cursor.move_right(root_, ed.metrics);
    }
    return root_;
}

fn surround_add(root: Buffer.Root, sel: Selection, left: []const u8, right: []const u8, allocator: Allocator, metrics: Buffer.Metrics) error{Stop}!struct { Buffer.Root, Selection, [2]Buffer.Nudge } {
    var begin = sel.begin;
    var end = sel.end;
    if (sel.is_reversed()) {
        end = sel.begin;
        begin = sel.end;
    }
    if (begin.row == end.row and end.col == begin.col) {
        end.move_right(root, metrics) catch {};
    }
    const right_row, const right_col, const root_right = root.insert_chars(end.row, end.col, right, allocator, metrics) catch return error.Stop;
    const left_row, const left_col, const root_ = root_right.insert_chars(begin.row, begin.col, left, allocator, metrics) catch return error.Stop;
    const nudges: [2]Buffer.Nudge = .{
        .insert(.{ .begin = end, .end = .{ .row = right_row, .col = right_col } }, root, root_right, metrics),
        .insert(.{ .begin = begin, .end = .{ .row = left_row, .col = left_col } }, root_right, root_, metrics),
    };

    if (begin.row == end.row) {
        try end.move_right(root_, metrics); // for left-bracket column shift on same row
    }
    try end.move_right(root_, metrics); // skip past right bracket
    return .{ root_, .{ .begin = begin, .end = end }, nudges };
}

fn move_noop(_: Buffer.Root, _: *Cursor, _: Buffer.Metrics) error{Stop}!void {}

fn move_cursor_word_right_end_helix(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try Editor.move_cursor_right(root, cursor, metrics);
    Editor.move_cursor_right_until(root, cursor, is_word_boundary_right_helix, metrics);
    try cursor.move_right(root, metrics);
}

fn move_cursor_to_char_left_beyond_eol(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics, ctx: command.Context) error{Stop}!void {
    var egc: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
        return error.Stop;
    var test_cursor = cursor.*;
    try test_cursor.move_left(root, metrics);
    while (true) {
        const curr_egc, _, _ = root.egc_at(test_cursor.row, test_cursor.col, metrics) catch return error.Stop;
        if (std.mem.eql(u8, curr_egc, egc)) {
            cursor.row = test_cursor.row;
            cursor.col = test_cursor.col;
            cursor.target = cursor.col;
            return;
        }
        test_cursor.move_left(root, metrics) catch return error.Stop;
    }
}

fn move_cursor_to_char_right_beyond_eol(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics, ctx: command.Context) error{Stop}!void {
    var egc: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
        return error.Stop;
    var test_cursor = cursor.*;
    while (true) {
        const curr_egc, _, _ = root.egc_at(test_cursor.row, test_cursor.col, metrics) catch return error.Stop;
        if (std.mem.eql(u8, curr_egc, egc)) {
            cursor.row = test_cursor.row;
            cursor.col = test_cursor.col;
            cursor.target = cursor.col;
            return;
        }
        test_cursor.move_right(root, metrics) catch return error.Stop;
    }
}

fn move_cursor_till_char_left_beyond_eol(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics, ctx: command.Context) error{Stop}!void {
    var egc: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
        return error.Stop;
    var test_cursor = cursor;
    try test_cursor.move_left(root, metrics);
    var prev = test_cursor.*;
    try prev.move_left(root, metrics);
    while (true) {
        const prev_egc, _, _ = root.egc_at(prev.row, prev.col, metrics) catch return error.Stop;
        if (std.mem.eql(u8, prev_egc, egc)) {
            cursor.row = test_cursor.row;
            cursor.col = test_cursor.col;
            cursor.target = cursor.col;
            return;
        }
        test_cursor.move_left(root, metrics) catch return error.Stop;
        prev.move_left(root, metrics) catch return error.Stop;
    }
}

fn move_cursor_till_char_right_beyond_eol(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics, ctx: command.Context) error{Stop}!void {
    var egc: []const u8 = undefined;
    if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
        return error.Stop;
    var test_cursor = cursor;
    try test_cursor.move_right(root, metrics);
    var next = test_cursor.*;
    try next.move_right(root, metrics);
    while (true) {
        const next_egc, _, _ = root.egc_at(next.row, next.col, metrics) catch return error.Stop;
        if (std.mem.eql(u8, next_egc, egc)) {
            cursor.row = test_cursor.row;
            cursor.col = test_cursor.col;
            cursor.target = cursor.col;
            return;
        }
        test_cursor.move_right(root, metrics) catch return error.Stop;
        next.move_right(root, metrics) catch return error.Stop;
    }
}

fn add_cursors_to_cursel_line_ends_helix(ed: *Editor, root: Buffer.Root, cursel: *CurSel) !void {
    const original_cursel = cursel.*;
    const sel = enable_selection(cursel, root, ed.metrics);
    sel.normalize();
    var row = sel.begin.row;
    const is_multiline = sel.begin.row != sel.end.row;
    var last_cursel: *CurSel = cursel;
    var first = true;

    const selection_goes_to_eol = sel.end.col == 0;
    const end_row = if (selection_goes_to_eol) sel.end.row else (sel.end.row + 1);
    while (row < end_row) : (row += 1) {
        const new_cursel = try ed.cursels.addOne(ed.allocator);
        new_cursel.* = CurSel{
            .selection = null,
            .cursor = .{
                .row = row,
                .col = 0,
            },
        };
        if (new_cursel.*) |*the_cursel| {
            if (!is_eol_right(root, &new_cursel.*.?.cursor, ed.metrics)) {
                if (first) {
                    first = false;
                    new_cursel.*.?.cursor.col = sel.begin.col;
                    if (is_multiline) {
                        new_cursel.*.?.cursor.col = try root.line_width(row, ed.metrics);
                        new_cursel.*.?.selection = Selection.from_cursor(&new_cursel.*.?.cursor);
                        new_cursel.*.?.selection.?.begin.col = sel.begin.col;
                        new_cursel.*.?.selection.?.end.target = new_cursel.*.?.selection.?.end.col;
                    } else if (original_cursel.selection) |the_sel| {
                        new_cursel.*.?.cursor = original_cursel.cursor;
                        new_cursel.*.?.selection = Selection.from_cursor(&new_cursel.*.?.cursor);
                        new_cursel.*.?.selection = the_sel;
                    }
                } else {
                    ed.select_line_at_cursor(root, &new_cursel.*.?, .exclude_eol);
                    new_cursel.*.?.selection.?.end.target = new_cursel.*.?.selection.?.end.col;
                }
                new_cursel.*.?.cursor.target = new_cursel.*.?.cursor.col;
            }
            last_cursel = the_cursel;
        }
    }
    if (is_multiline and !selection_goes_to_eol) {
        if (last_cursel.selection) |*sel_| {
            last_cursel.cursor.col = sel.end.col;
            sel_.*.end.col = sel.end.col;
            sel_.*.end.target = sel.end.col;
        }
    }
}

fn insert_before(editor: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator) !Buffer.Root {
    var root_: Buffer.Root = root;
    const cursor: *Cursor = &cursel.cursor;

    check_selection(cursel, root, editor.metrics);
    if (cursel.selection) |sel_| {
        var sel = sel_;
        sel.normalize();
        cursor.move_to(root, sel.begin.row, sel.begin.col, editor.metrics) catch {};

        if (std.mem.endsWith(u8, text, "\n")) {
            cursor.move_begin();
        }
    } else if (std.mem.endsWith(u8, text, "\n")) {
        cursor.move_begin();
    }

    cursel.disable_selection();
    const begin = cursel.cursor;
    const before = root_;
    cursor.row, cursor.col, root_ = try root_.insert_chars(cursor.row, cursor.col, text, allocator, editor.metrics);
    cursor.target = cursor.col;
    cursel.selection = Selection{ .begin = begin, .end = cursor.* };
    editor.nudge_insert(.insert(.{ .begin = begin, .end = cursor.* }, before, root_, editor.metrics), cursel, text.len);
    return root_;
}

fn insert_replace_selection(editor: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator) !Buffer.Root {
    // replaces the selection, if no selection, replaces the current
    // character and sets the selection to the replacement text
    var root_: Buffer.Root = root;
    check_selection(cursel, root, editor.metrics);

    if (cursel.selection == null) {
        // Select current character to replace it
        Editor.with_selection_const(root, move_noop, cursel, editor.metrics) catch {};
    }
    root_ = editor.delete_selection(root, cursel, allocator) catch root;

    const cursor = &cursel.cursor;
    const begin = cursel.cursor;
    const before = root_;
    cursor.row, cursor.col, root_ = try root_.insert_chars(cursor.row, cursor.col, text, allocator, editor.metrics);
    cursor.target = cursor.col;
    cursel.selection = Selection{ .begin = begin, .end = cursor.* };
    editor.nudge_insert(.insert(.{ .begin = begin, .end = cursor.* }, before, root_, editor.metrics), cursel, text.len);
    return root_;
}

fn insert_after(editor: *Editor, root: Buffer.Root, cursel: *CurSel, text: []const u8, allocator: Allocator) !Buffer.Root {
    var root_: Buffer.Root = root;
    const cursor = &cursel.cursor;
    check_selection(cursel, root, editor.metrics);
    if (std.mem.endsWith(u8, text, "\n")) {
        move_cursor_carriage_return(root, cursel.*, cursor, editor.metrics) catch {};
    } else {
        if (cursel.selection) |sel_| {
            var sel = sel_;
            sel.normalize();
            cursor.move_to(root, sel.end.row, sel.end.col, editor.metrics) catch {};
        } else {
            cursor.move_right(root_, editor.metrics) catch {};
        }
    }

    cursel.disable_selection();
    const begin = cursel.cursor;
    const before = root_;
    cursor.row, cursor.col, root_ = try root_.insert_chars(cursor.row, cursor.col, text, allocator, editor.metrics);
    cursor.target = cursor.col;
    cursel.selection = Selection{ .begin = begin, .end = cursor.* };
    editor.nudge_insert(.insert(.{ .begin = begin, .end = cursor.* }, before, root_, editor.metrics), cursel, text.len);
    return root_;
}

fn is_eol_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    const line_width = root.line_width(cursor.row, metrics) catch return true;
    if (cursor.col >= line_width)
        return true;
    return false;
}

fn is_not_whitespace_or_eol(c: []const u8) bool {
    return !Editor.is_whitespace_or_eol(c);
}

fn is_whitespace_or_eol_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return cursor.test_at(root, Editor.is_whitespace_or_eol, metrics);
}

fn is_non_whitespace_or_eol_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    return cursor.test_at(root, is_not_whitespace_or_eol, metrics);
}

fn is_long_word_boundary_left(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (cursor.test_at(root, Editor.is_whitespace, metrics)) return false;
    var next = cursor.*;
    next.move_left(root, metrics) catch return true;

    const next_is_whitespace = Editor.is_whitespace_at_cursor(root, &next, metrics);
    if (next_is_whitespace) return true;

    const curr_is_non_word = is_non_whitespace_or_eol_at_cursor(root, cursor, metrics);
    const next_is_non_word = is_non_whitespace_or_eol_at_cursor(root, &next, metrics);
    return curr_is_non_word != next_is_non_word;
}

fn move_cursor_long_word_left(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try Editor.move_cursor_left(root, cursor, metrics);

    // Consume " "
    while (Editor.is_whitespace_at_cursor(root, cursor, metrics)) {
        try Editor.move_cursor_left(root, cursor, metrics);
    }

    var next = cursor.*;
    next.move_left(root, metrics) catch return;
    var next_next = next;
    next_next.move_left(root, metrics) catch return;

    const cur = next.test_at(root, is_not_whitespace_or_eol, metrics);
    const nxt = next_next.test_at(root, is_not_whitespace_or_eol, metrics);
    if (cur != nxt) {
        try Editor.move_cursor_left(root, cursor, metrics);
        return;
    } else {
        try move_cursor_long_word_left(root, cursor, metrics);
    }
}

fn is_word_boundary_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_right(root, metrics) catch return true;

    const next_is_whitespace = Editor.is_whitespace_at_cursor(root, &next, metrics);
    if (next_is_whitespace) return true;

    const curr_is_non_word = is_non_whitespace_or_eol_at_cursor(root, cursor, metrics);
    const next_is_non_word = is_non_whitespace_or_eol_at_cursor(root, &next, metrics);
    return curr_is_non_word != next_is_non_word;
}

fn move_cursor_long_word_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    try cursor.move_right(root, metrics);
    Editor.move_cursor_right_until(root, cursor, is_long_word_boundary_left, metrics);
}

fn is_long_word_boundary_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
    if (Editor.is_whitespace_at_cursor(root, cursor, metrics)) return false;
    var next = cursor.*;
    next.move_right(root, metrics) catch return true;

    const next_is_whitespace = Editor.is_whitespace_at_cursor(root, &next, metrics);
    if (next_is_whitespace) return true;

    const curr_is_non_word = is_non_whitespace_or_eol_at_cursor(root, cursor, metrics);
    const next_is_non_word = is_non_whitespace_or_eol_at_cursor(root, &next, metrics);
    return curr_is_non_word != next_is_non_word;
}

fn move_cursor_long_word_right_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    // try Editor.move_cursor_right(root, cursor, metrics);
    Editor.move_cursor_right_until(root, cursor, is_long_word_boundary_right, metrics);
    try cursor.move_right(root, metrics);
}

const pasting_function = @TypeOf(insert_before);
const find_char_function = @TypeOf(move_cursor_to_char_left_beyond_eol);

fn paste_helix(ctx: command.Context, do_paste: pasting_function) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    var text_: []const u8 = undefined;

    const clipboard = tui.clipboard();
    const clipboard_entries: []const tui.Clipboard.Entry = if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&text_)}))
        &[_]tui.Clipboard.Entry{.{ .text = text_ }}
    else
        clipboard.get_group(0);

    if (clipboard_entries.len == 0) {
        ed.logger.print("paste: nothing to paste", .{});
        return;
    }

    const b = try ed.buf_for_update();
    var root = b.root;

    // Chunks from clipboard are paired to selections
    // If more selections than chunks in the clipboard, the exceding selections
    // use the last chunk in the clipboard

    var bytes: usize = 0;
    for (ed.cursels.items, 0..) |*cursel_, idx| if (cursel_.*) |*cursel| {
        if (idx < clipboard_entries.len) {
            root = try do_paste(ed, root, cursel, clipboard_entries[idx].text, b.allocator);
            bytes += clipboard_entries[idx].text.len;
        } else {
            bytes += clipboard_entries[clipboard_entries.len - 1].text.len;
            root = try do_paste(ed, root, cursel, clipboard_entries[clipboard_entries.len - 1].text, b.allocator);
        }
    };
    ed.logger.print("paste: {d} bytes", .{bytes});

    try ed.update_buf(root, ctx.now);
    ed.clamp(ctx.now);
    ed.need_render();
}

fn move_cursor_carriage_return(root: Buffer.Root, cursel: CurSel, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    if (is_cursel_from_extend_line_below(cursel)) {
        //The cursor is already beginning next line
        return;
    }
    if (!Editor.is_eol_right(root, cursor, metrics)) {
        try Editor.move_cursor_end(root, cursor, metrics);
    }
    try Editor.move_cursor_right(root, cursor, metrics);
}

fn is_cursel_from_extend_line_below(cursel: CurSel) bool {
    if (cursel.selection) |sel_| {
        var sel = sel_;
        sel.normalize();
        return sel.end.row != sel.begin.row and sel.end.col == 0;
    }
    return false;
}

fn switch_to_lowercase_cursel(
    ed: *Editor,
    root: Buffer.Root,
    cursel: *CurSel,
    allocator: Allocator,
    _: command.Context,
) error{Stop}!Buffer.Root {
    const saved = cursel.*;
    defer cursel.* = saved;

    const selection = enable_selection(cursel, root, ed.metrics);

    const ucased = blk: {
        const selected_text = Editor.copy_selection(root, selection.*, allocator, ed.metrics) catch return error.Stop;
        defer allocator.free(selected_text);

        break :blk Buffer.unicode.to_lower(allocator, selected_text) catch return error.Stop;
    };
    defer allocator.free(ucased);

    return insert_replace_selection(ed, root, cursel, ucased, allocator) catch return error.Stop;
}

const private = @This();
// exports for unittests
pub const test_internal = struct {
    pub const move_cursor_long_word_right = private.move_cursor_long_word_right;
    pub const move_cursor_long_word_left = private.move_cursor_long_word_left;
    pub const move_cursor_long_word_right_end = private.move_cursor_long_word_right_end;
    pub const move_cursor_word_right_helix = private.move_cursor_word_right_helix;
    pub const move_cursor_word_left_helix = private.move_cursor_word_left_helix;
    pub const move_cursor_word_right_end_helix = private.move_cursor_word_right_end_helix;
    pub const move_cursor_to_char_left_beyond_eol = private.move_cursor_to_char_left_beyond_eol;
    pub const move_cursor_to_char_right_beyond_eol = private.move_cursor_to_char_right_beyond_eol;
    pub const move_cursor_till_char_left_beyond_eol = private.move_cursor_till_char_left_beyond_eol;
    pub const move_cursor_till_char_right_beyond_eol = private.move_cursor_till_char_right_beyond_eol;
    pub const insert_before = private.insert_before;
    pub const insert_replace_selection = private.insert_replace_selection;
    pub const insert_after = private.insert_after;
    pub const surround_add = private.surround_add;
    pub const to_insert_before = private.to_insert_before;
    pub const Movement = private.Movement;
    pub const InsertEntry = private.InsertEntry;
    pub const range_of = private.range_of;
    pub const cursor_char = private.cursor_char;
    pub const set_range = private.set_range;
    pub const put_cursor = private.put_cursor;
    pub const collapse = private.collapse;
    pub const to_insert_after = private.to_insert_after;
    pub const from_insert = private.from_insert;
};
