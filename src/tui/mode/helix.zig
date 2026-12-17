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
    insert_entry: InsertEntry = .insert,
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
const Movement = enum { move, extend, beam };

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
    if (movement != .extend) return .from_cursor(&pos);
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
        place(root, cursel, put_cursor(root, sel, pos, movement, ed.metrics), movement, ed.metrics);
        cursel.cursor.target = pos.target;
    };
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn overlaps(a: Selection, b: Selection) bool {
    const a_ = normalized(a);
    const b_ = normalized(b);
    return a_.begin.eql(b_.begin) or (a_.end.right_of(b_.begin) and b_.end.right_of(a_.begin));
}

fn merge(a: Selection, b: Selection) Selection {
    if (!is_forward(a) and !is_forward(b) and !a.empty() and !b.empty()) return .{
        .begin = if (a.begin.right_of(b.begin)) a.begin else b.begin,
        .end = if (a.end.right_of(b.end)) b.end else a.end,
    };
    const a_ = normalized(a);
    const b_ = normalized(b);
    return .{
        .begin = if (a_.begin.right_of(b_.begin)) b_.begin else a_.begin,
        .end = if (a_.end.right_of(b_.end)) a_.end else b_.end,
    };
}

fn merge_ranges(ed: *Editor) void {
    const root = ed.buf_root() catch return;
    const Item = struct { cursel: CurSel, range: Selection, primary: bool };
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(ed.allocator);
    const primary = ed.get_primary();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        items.append(ed.allocator, .{ .cursel = cursel.*, .range = range_of(root, cursel, ed.metrics), .primary = cursel == primary }) catch return;
    };
    if (items.items.len < 2) return;
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return normalized(b.range).begin.right_of(normalized(a.range).begin);
        }
    }.less);
    var last: usize = 0;
    for (items.items[1..]) |item| {
        const into = &items.items[last];
        if (!overlaps(into.range, item.range)) {
            last += 1;
            items.items[last] = item;
            continue;
        }
        into.range = merge(into.range, item.range);
        into.primary = into.primary or item.primary;
        if (has_range(&into.cursel) or has_range(&item.cursel))
            set_range(root, &into.cursel, into.range, ed.metrics);
    }
    if (last + 1 == items.items.len) return;
    ed.cursels.clearRetainingCapacity();
    for ([_]bool{ false, true }) |is_primary| for (items.items[0 .. last + 1]) |item| if (item.primary == is_primary) {
        ed.cursels.appendAssumeCapacity(item.cursel);
    };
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
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn object_selection(ctx: command.Context, object: SelectionMotion) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
        set_range(root, cursel, try object(root, range_of(root, cursel, ed.metrics), ed.metrics), ed.metrics);
    merge_ranges(ed);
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

fn search_helix(ctx: command.Context, direction: Direction) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const saved = try ed.allocator.dupe(?CurSel, ed.cursels.items);
    defer ed.allocator.free(saved);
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
    const match = normalized(found.selection orelse {
        ed.cursels.clearRetainingCapacity();
        try ed.cursels.appendSlice(ed.allocator, saved);
        return;
    });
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

const Direction = enum { forward, backward };

fn place(root: Buffer.Root, cursel: *CurSel, sel: Selection, movement: Movement, metrics: Buffer.Metrics) void {
    if (movement != .beam) return set_range(root, cursel, sel, metrics);
    cursel.selection = null;
    cursel.cursor = sel.end;
    cursel.cursor.target = cursel.cursor.col;
}

fn count_of(ctx: command.Context) ?usize {
    var count: usize = 0;
    return if (ctx.args.match(.{tp.extract(&count)}) catch false) count else null;
}

fn buffer_end(root: Buffer.Root, metrics: Buffer.Metrics) Cursor {
    var pos: Cursor = .{};
    pos.move_buffer_end(root, metrics);
    return pos;
}

fn line_start_pos(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) Cursor {
    return if (row < root.lines()) .{ .row = row } else buffer_end(root, metrics);
}

fn char_at(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) ?[]const u8 {
    const lines = root.lines();
    if (pos.row >= lines) return null;
    const width = root.line_width(pos.row, metrics) catch return null;
    if (pos.col >= width) return if (pos.row + 1 < lines) "\n" else null;
    const egc, _, _ = root.egc_at(pos.row, pos.col, metrics) catch return null;
    return egc;
}

fn char_before(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) ?[]const u8 {
    if (pos.row == 0 and pos.col == 0) return null;
    return char_at(root, prev_boundary(root, pos, metrics), metrics);
}

const CharCategory = enum { whitespace, eol, word, punctuation, unknown };

fn categorize(egc: []const u8) CharCategory {
    const c = egc[0];
    if (c == '\n' or c == '\r') return .eol;
    if (c < 0x80) return if (c == ' ' or c == '\t' or c == 0x0b or c == 0x0c)
        .whitespace
    else if (std.ascii.isAlphanumeric(c) or c == '_')
        .word
    else if (std.ascii.isPrint(c))
        .punctuation
    else
        .unknown;
    const len = std.unicode.utf8ByteSequenceLength(c) catch return .unknown;
    if (len > egc.len) return .unknown;
    const codepoint = std.unicode.utf8Decode(egc[0..len]) catch return .unknown;
    return switch (codepoint) {
        0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => .whitespace,
        else => .word,
    };
}

fn is_eol_char(egc: []const u8) bool {
    return categorize(egc) == .eol;
}

fn is_whitespace_char(egc: []const u8) bool {
    return switch (categorize(egc)) {
        .whitespace, .eol => true,
        else => false,
    };
}

const WordTarget = enum {
    next_word_start,
    next_word_end,
    prev_word_start,
    next_long_word_start,
    next_long_word_end,
    prev_long_word_start,

    fn direction(self: WordTarget) Direction {
        return switch (self) {
            .prev_word_start, .prev_long_word_start => .backward,
            else => .forward,
        };
    }
};

fn is_word_boundary(a: []const u8, b: []const u8) bool {
    return categorize(a) != categorize(b);
}

fn is_long_word_boundary(a: []const u8, b: []const u8) bool {
    const category_a = categorize(a);
    const category_b = categorize(b);
    if ((category_a == .word and category_b == .punctuation) or (category_a == .punctuation and category_b == .word))
        return false;
    return category_a != category_b;
}

fn reached_target(target: WordTarget, prev: []const u8, next: []const u8) bool {
    return switch (target) {
        .next_word_start => is_word_boundary(prev, next) and (is_eol_char(next) or !is_whitespace_char(next)),
        .next_word_end, .prev_word_start => is_word_boundary(prev, next) and (!is_whitespace_char(prev) or is_eol_char(next)),
        .next_long_word_start => is_long_word_boundary(prev, next) and (is_eol_char(next) or !is_whitespace_char(next)),
        .next_long_word_end, .prev_long_word_start => is_long_word_boundary(prev, next) and (!is_whitespace_char(prev) or is_eol_char(next)),
    };
}

fn char_toward(root: Buffer.Root, pos: Cursor, direction: Direction, metrics: Buffer.Metrics) ?[]const u8 {
    return switch (direction) {
        .forward => char_at(root, pos, metrics),
        .backward => char_before(root, pos, metrics),
    };
}

fn step_toward(root: Buffer.Root, pos: Cursor, direction: Direction, metrics: Buffer.Metrics) Cursor {
    return switch (direction) {
        .forward => next_boundary(root, pos, metrics),
        .backward => prev_boundary(root, pos, metrics),
    };
}

fn range_to_target(root: Buffer.Root, origin: Selection, target: WordTarget, metrics: Buffer.Metrics) Selection {
    const direction = target.direction();
    var anchor = origin.begin;
    var head = origin.end;
    var prev_ch = char_toward(root, head, if (direction == .forward) .backward else .forward, metrics);
    while (char_toward(root, head, direction, metrics)) |ch| {
        if (!is_eol_char(ch)) break;
        prev_ch = ch;
        head = step_toward(root, head, direction, metrics);
    }
    if (prev_ch) |ch| {
        if (is_eol_char(ch)) anchor = head;
    }
    const head_start = head;
    while (char_toward(root, head, direction, metrics)) |next_ch| {
        if (prev_ch == null or reached_target(target, prev_ch.?, next_ch)) {
            if (!head.eql(head_start)) break;
            anchor = head;
        }
        prev_ch = next_ch;
        head = step_toward(root, head, direction, metrics);
    }
    return .{ .begin = anchor, .end = head };
}

fn word_move(root: Buffer.Root, sel: Selection, count: usize, target: WordTarget, metrics: Buffer.Metrics) Selection {
    const head = sel.end;
    switch (target.direction()) {
        .backward => if (head.row == 0 and head.col == 0) return sel,
        .forward => if (head.eql(buffer_end(root, metrics))) return sel,
    }
    var range: Selection = switch (target.direction()) {
        .backward => if (is_forward(sel))
            .{ .begin = head, .end = prev_boundary(root, head, metrics) }
        else
            .{ .begin = next_boundary(root, head, metrics), .end = head },
        .forward => if (is_forward(sel))
            .{ .begin = prev_boundary(root, head, metrics), .end = head }
        else
            .{ .begin = head, .end = next_boundary(root, head, metrics) },
    };
    for (0..count) |_| {
        const next = range_to_target(root, range, target, metrics);
        if (next.eql(range)) break;
        range = next;
    }
    return range;
}

fn word_motion(ctx: command.Context, target: WordTarget, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const repeat = repeat_of(ctx);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        const word = word_move(root, sel, repeat, target, ed.metrics);
        set_range(root, cursel, switch (movement) {
            .extend => put_cursor(root, sel, cursor_char(root, word, ed.metrics), .extend, ed.metrics),
            else => word,
        }, ed.metrics);
    };
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const FindKind = enum { to, till };

fn find_char_pos(root: Buffer.Root, sel: Selection, egc: []const u8, direction: Direction, kind: FindKind, metrics: Buffer.Metrics) ?Cursor {
    const cursor = cursor_char(root, sel, metrics);
    const after = next_boundary(root, cursor, metrics);
    var pos = switch (kind) {
        .to => if (direction == .forward) after else cursor,
        .till => if (direction == .forward) next_boundary(root, after, metrics) else prev_boundary(root, cursor, metrics),
    };
    switch (direction) {
        .forward => while (char_at(root, pos, metrics)) |ch| : (pos = next_boundary(root, pos, metrics)) {
            if (std.mem.eql(u8, ch, egc)) break;
        } else return null,
        .backward => while (char_before(root, pos, metrics)) |ch| {
            pos = prev_boundary(root, pos, metrics);
            if (std.mem.eql(u8, ch, egc)) break;
        } else return null,
    }
    return switch (kind) {
        .to => pos,
        .till => if (direction == .forward) prev_boundary(root, pos, metrics) else next_boundary(root, pos, metrics),
    };
}

fn find_char(ctx: command.Context, direction: Direction, kind: FindKind, movement: Movement) command.Result {
    var egc: []const u8 = undefined;
    if (!try ctx.args.match(.{tp.extract(&egc)})) return error.Stop;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        const pos = find_char_pos(root, sel, egc, direction, kind, ed.metrics) orelse continue;
        const from = if (movement == .extend) sel else collapse(root, sel, ed.metrics);
        set_range(root, cursel, put_cursor(root, from, pos, .extend, ed.metrics), ed.metrics);
    };
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn char_left(root: Buffer.Root, pos: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    pos.move_left(root, metrics) catch return error.Stop;
}

fn char_right(root: Buffer.Root, pos: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
    pos.move_right(root, metrics) catch return error.Stop;
}

fn vertical_motion(ctx: command.Context, direction: Direction, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const repeat = repeat_of(ctx);
    const last = root.lines() - 1;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        var pos = cursor_char(root, sel, ed.metrics);
        if (pos.eql(cursel.cursor)) pos.target = cursel.cursor.target;
        const row = switch (direction) {
            .forward => @min(pos.row + repeat, last),
            .backward => pos.row -| repeat,
        };
        if (movement == .extend and row == last and (root.line_width(row, ed.metrics) catch 0) == 0) continue;
        for (0..repeat) |_| (switch (direction) {
            .forward => pos.move_down(root, ed.metrics),
            .backward => pos.move_up(root, ed.metrics),
        }) catch break;
        place(root, cursel, put_cursor(root, sel, pos, movement, ed.metrics), movement, ed.metrics);
        cursel.cursor.target = pos.target;
    };
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const LineTarget = *const fn (root: Buffer.Root, row: usize, metrics: Buffer.Metrics) ?Cursor;

fn line_motion(ctx: command.Context, target: LineTarget, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        const pos = target(root, cursor_char(root, sel, ed.metrics).row, ed.metrics) orelse continue;
        place(root, cursel, put_cursor(root, sel, pos, movement, ed.metrics), movement, ed.metrics);
    };
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn line_start_target(_: Buffer.Root, row: usize, _: Buffer.Metrics) ?Cursor {
    return .{ .row = row };
}

fn line_end_target(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) ?Cursor {
    const end: Cursor = .{ .row = row, .col = root.line_width(row, metrics) catch 0 };
    return if (end.col == 0) end else prev_boundary(root, end, metrics);
}

fn line_end_newline_target(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) ?Cursor {
    return .{ .row = row, .col = root.line_width(row, metrics) catch 0 };
}

fn first_nonwhitespace_target(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) ?Cursor {
    var pos: Cursor = .{ .row = row };
    while (char_at(root, pos, metrics)) |ch| : (pos = next_boundary(root, pos, metrics)) {
        if (is_eol_char(ch)) return null;
        if (!is_whitespace_char(ch)) return pos;
    }
    return null;
}

fn line_indent_target(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) ?Cursor {
    return first_nonwhitespace_target(root, row, metrics) orelse .{ .row = row };
}

fn last_line(root: Buffer.Root, metrics: Buffer.Metrics) usize {
    const lines = root.lines();
    return if (lines > 1 and (root.line_width(lines - 1, metrics) catch 0) == 0) lines - 2 else lines - 1;
}

const FileTarget = *const fn (root: Buffer.Root, count: ?usize, metrics: Buffer.Metrics) ?Cursor;

fn file_start_target(root: Buffer.Root, count: ?usize, metrics: Buffer.Metrics) ?Cursor {
    return if (count) |_| line_target(root, count, metrics) else .{};
}

fn line_target(root: Buffer.Root, count: ?usize, metrics: Buffer.Metrics) ?Cursor {
    const line = count orelse return null;
    return .{ .row = @min(line -| 1, last_line(root, metrics)) };
}

fn last_line_target(root: Buffer.Root, _: ?usize, metrics: Buffer.Metrics) ?Cursor {
    return .{ .row = last_line(root, metrics) };
}

fn goto_motion(ctx: command.Context, target: FileTarget, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const pos = target(root, count_of(ctx), ed.metrics) orelse return;
    try ed.send_editor_jump_source();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
        set_range(root, cursel, put_cursor(root, range_of(root, cursel, ed.metrics), pos, movement, ed.metrics), ed.metrics);
    merge_ranges(ed);
    ed.clamp(ctx.now);
    try ed.send_editor_jump_destination();
}

const Page = enum { up, down, half_up, half_down };

fn page_motion(ctx: command.Context, page: Page, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const screen = ed.screen_cursor(&ed.get_primary().cursor);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        var pos = cursor_char(root, sel, ed.metrics);
        if (pos.eql(cursel.cursor)) pos.target = cursel.cursor.target;
        switch (page) {
            .up => pos.move_page_up(root, &ed.view, ed.metrics),
            .down => pos.move_page_down(root, &ed.view, ed.metrics),
            .half_up => pos.move_half_page_up(root, &ed.view, ed.metrics),
            .half_down => pos.move_half_page_down(root, &ed.view, ed.metrics),
        }
        place(root, cursel, put_cursor(root, sel, pos, movement, ed.metrics), movement, ed.metrics);
        cursel.cursor.target = pos.target;
    };
    merge_ranges(ed);
    if (screen) |cursor|
        ed.update_scroll_dest_abs(ed.get_primary().cursor.row -| cursor.row, ctx.now)
    else
        ed.clamp(ctx.now);
}

fn is_empty_line(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) bool {
    return row + 1 < root.lines() and (root.line_width(row, metrics) catch 0) == 0;
}

fn next_paragraph(root: Buffer.Root, sel: Selection, count: usize, movement: Movement, metrics: Buffer.Metrics) Selection {
    const lines = root.lines();
    const cursor = cursor_char(root, sel, metrics);
    var line = cursor.row;
    const line_end: Cursor = .{ .row = line, .col = root.line_width(line, metrics) catch 0 };
    const last_char = cursor.eql(if (line + 1 < lines) line_end else prev_boundary(root, line_end, metrics));
    const empty_to_line = is_empty_line(root, line, metrics) and !is_empty_line(root, @min(line + 1, lines - 1), metrics);
    if (empty_to_line and last_char) line += 1;
    var last = line;
    for (0..count) |_| {
        while (line < lines and !is_empty_line(root, line, metrics)) line += 1;
        while (line < lines and is_empty_line(root, line, metrics)) line += 1;
        if (line == last) break;
        last = line;
    }
    const head = line_start_pos(root, line, metrics);
    const anchor = switch (movement) {
        .extend => put_cursor(root, sel, head, .extend, metrics).begin,
        else => if (empty_to_line and last_char) sel.end else cursor,
    };
    return .{ .begin = anchor, .end = head };
}

fn prev_paragraph(root: Buffer.Root, sel: Selection, count: usize, movement: Movement, metrics: Buffer.Metrics) Selection {
    const cursor = cursor_char(root, sel, metrics);
    var line = cursor.row;
    const first_char = cursor.col == 0;
    const empty_to_line = is_empty_line(root, line -| 1, metrics) and !is_empty_line(root, line, metrics);
    if (empty_to_line and !first_char) line += 1;
    var last = line;
    for (0..count) |_| {
        while (line > 0 and is_empty_line(root, line - 1, metrics)) line -= 1;
        while (line > 0 and !is_empty_line(root, line - 1, metrics)) line -= 1;
        if (line == last) break;
        last = line;
    }
    const head = line_start_pos(root, line, metrics);
    const anchor = switch (movement) {
        .extend => put_cursor(root, sel, head, .extend, metrics).begin,
        else => if (empty_to_line and first_char) cursor else sel.end,
    };
    return .{ .begin = anchor, .end = head };
}

const ParagraphMotion = *const fn (root: Buffer.Root, sel: Selection, count: usize, movement: Movement, metrics: Buffer.Metrics) Selection;

fn paragraph_motion(ctx: command.Context, motion: ParagraphMotion, movement: Movement) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const repeat = repeat_of(ctx);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
        set_range(root, cursel, motion(root, range_of(root, cursel, ed.metrics), repeat, movement, ed.metrics), ed.metrics);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn line_range(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) struct { usize, usize } {
    const range = normalized(sel);
    const to = if (range.empty()) range.end else prev_boundary(root, range.end, metrics);
    return .{ range.begin.row, @max(to.row, range.begin.row) };
}

fn with_direction_of(sel: Selection, range: Selection) Selection {
    return if (sel.begin.right_of(sel.end)) reversed(range) else range;
}

fn extend_line_below_range(root: Buffer.Root, sel: Selection, count: usize, metrics: Buffer.Metrics) Selection {
    const lines = root.lines();
    const start_line, const end_line = line_range(root, sel, metrics);
    const start = line_start_pos(root, start_line, metrics);
    const end = line_start_pos(root, @min(end_line + 1, lines), metrics);
    const range = normalized(sel);
    const below = if (range.begin.eql(start) and range.end.eql(end)) end_line + count + 1 else end_line + count;
    return .{ .begin = start, .end = line_start_pos(root, @min(below, lines), metrics) };
}

fn line_bounds_range(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) error{Stop}!Selection {
    const start_line, const end_line = line_range(root, sel, metrics);
    return with_direction_of(sel, .{
        .begin = line_start_pos(root, start_line, metrics),
        .end = line_start_pos(root, @min(end_line + 1, root.lines()), metrics),
    });
}

fn shrink_line_bounds_range(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) error{Stop}!Selection {
    const lines = root.lines();
    const start_line, const end_line = line_range(root, sel, metrics);
    if (start_line == end_line) return sel;
    const range = normalized(sel);
    var start = line_start_pos(root, start_line, metrics);
    var end = line_start_pos(root, @min(end_line + 1, lines), metrics);
    if (!start.eql(range.begin)) start = line_start_pos(root, @min(start_line + 1, lines), metrics);
    if (!end.eql(range.end)) end = line_start_pos(root, end_line, metrics);
    return with_direction_of(sel, .{ .begin = start, .end = end });
}

fn pos_at_col(root: Buffer.Root, row: usize, col: usize, metrics: Buffer.Metrics) ?Cursor {
    const width = root.line_width(row, metrics) catch return null;
    if (col > width) return null;
    if (col < width) {
        _, _, const offset = root.egc_at(row, col, metrics) catch return null;
        if (offset != 0) return null;
    }
    return .{ .row = row, .col = col, .target = col };
}

fn copy_selection_on_line(ctx: command.Context, direction: Direction) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const count = repeat_of(ctx);
    const lines = root.lines();
    const primary = ed.get_primary();
    var copies: std.ArrayList(CurSel) = .empty;
    defer copies.deinit(ed.allocator);
    var primary_copies: std.ArrayList(CurSel) = .empty;
    defer primary_copies.deinit(ed.allocator);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        const head, const anchor = if (is_forward(sel))
            .{ prev_boundary(root, sel.end, ed.metrics), sel.begin }
        else
            .{ sel.end, prev_boundary(root, sel.begin, ed.metrics) };
        const height = @max(head.row, anchor.row) - @min(head.row, anchor.row) + 1;
        const list = if (cursel == primary) &primary_copies else &copies;
        var added: usize = 0;
        var i: usize = 0;
        while (added < count) : (i += 1) {
            const offset = (i + 1) * height;
            const anchor_row = if (direction == .forward) anchor.row + offset else anchor.row -| offset;
            const head_row = if (direction == .forward) head.row + offset else head.row -| offset;
            if (anchor_row >= lines or head_row >= lines) break;
            if (pos_at_col(root, anchor_row, anchor.col, ed.metrics)) |copy_anchor| if (pos_at_col(root, head_row, head.col, ed.metrics)) |copy_head| {
                var copy: CurSel = .{};
                set_range(root, &copy, put_cursor(root, .from_cursor(&copy_anchor), copy_head, .extend, ed.metrics), ed.metrics);
                try list.append(ed.allocator, copy);
                added += 1;
            };
            if (anchor_row == 0 and head_row == 0) break;
        }
    };
    if (copies.items.len == 0 and primary_copies.items.len == 0) return;
    var cursels: std.ArrayList(CurSel) = .empty;
    defer cursels.deinit(ed.allocator);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (cursel != primary) try cursels.append(ed.allocator, cursel.*);
    };
    try cursels.appendSlice(ed.allocator, copies.items);
    try cursels.append(ed.allocator, primary.*);
    try cursels.appendSlice(ed.allocator, primary_copies.items);
    ed.cursels.clearRetainingCapacity();
    for (cursels.items) |cursel| (try ed.cursels.addOne(ed.allocator)).* = cursel;
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn flow_selection(ctx: command.Context, name: []const u8) command.Result {
    try command.executeName(name, ctx);
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (has_range(cursel)) set_range(root, cursel, normalized(cursel.selection.?), ed.metrics);
    };
}

fn extend_search(ctx: command.Context, direction: Direction) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const saved = try ed.allocator.dupe(?CurSel, ed.cursels.items);
    defer ed.allocator.free(saved);
    try search_helix(ctx, direction);
    var found = ed.get_primary().*;
    found.meta = .empty;
    ed.cursels.clearRetainingCapacity();
    for (saved) |cursel_| if (cursel_) |cursel| {
        var kept = cursel;
        kept.meta = .empty;
        (try ed.cursels.addOne(ed.allocator)).* = kept;
    };
    (try ed.cursels.addOne(ed.allocator)).* = found;
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn has_range(cursel: *const CurSel) bool {
    const sel = cursel.selection orelse return false;
    return !sel.empty();
}

fn is_single_grapheme(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) bool {
    const range = normalized(sel);
    return next_boundary(root, range.begin, metrics).eql(range.end);
}

fn fits_beams(ed: *Editor, root: Buffer.Root) bool {
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        if (has_range(cursel) and !is_single_grapheme(root, cursel.selection.?, ed.metrics)) return false;
    };
    return true;
}

fn run_on_beams(ed: *Editor, name: []const u8, ctx: command.Context) command.Result {
    const root = try ed.buf_root();
    const forward = try ed.allocator.alloc(?bool, ed.cursels.items.len);
    defer ed.allocator.free(forward);
    for (ed.cursels.items, forward) |*cursel_, *is_forward_| {
        is_forward_.* = null;
        if (cursel_.*) |*cursel| if (has_range(cursel)) {
            const sel = cursel.selection.?;
            is_forward_.* = is_forward(sel);
            cursel.cursor = cursor_char(root, sel, ed.metrics);
            cursel.selection = null;
        };
    }
    try command.executeName(name, ctx);
    if (ed.cursels.items.len != forward.len) return;
    const root_ = try ed.buf_root();
    for (ed.cursels.items, forward) |*cursel_, is_forward_| if (cursel_.*) |*cursel| if (is_forward_) |forward_| {
        const range: Selection = .{ .begin = cursel.cursor, .end = next_boundary(root_, cursel.cursor, ed.metrics) };
        set_range(root_, cursel, if (forward_) range else reversed(range), ed.metrics);
    };
}

const PairSide = enum { open, close };

fn insert_pair(ctx: command.Context, name: []const u8, side: PairSide) command.Result {
    var left: []const u8 = undefined;
    var right: []const u8 = undefined;
    if (!try ctx.args.match(.{ tp.extract(&left), tp.extract(&right) }))
        return error.InvalidSmartInsertPairArguments;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    if (fits_beams(ed, try ed.buf_root())) return run_on_beams(ed, name, ctx);
    try insert_at_heads(ed, if (side == .open) left else right, ctx.now);
}

fn insert_at_heads(ed: *Editor, text: []const u8, now: std.Io.Timestamp) command.Result {
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const range: ?Selection = if (has_range(cursel)) cursel.selection.? else null;
        if (range) |sel| {
            cursel.cursor = cursor_char(root, sel, ed.metrics);
            cursel.selection = null;
        }
        const at = cursel.cursor;
        const before = root;
        root = try ed.insert(root, cursel, text, b.allocator);
        if (range) |sel| {
            var mapped = sel;
            mapped.nudge_insert(.insert(.{ .begin = at, .end = cursel.cursor }, before, root, ed.metrics));
            set_range(root, cursel, mapped, ed.metrics);
        }
    };
    try ed.update_buf(root, now);
    ed.clamp(now);
}

const DeleteRegion = *const fn (root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection;

fn delete_at_heads(ed: *Editor, region: DeleteRegion, direction: Direction, now: std.Io.Timestamp) command.Result {
    const b = try ed.buf_for_update();
    var root = b.root;
    var insert_newline = false;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const range: ?Selection = if (has_range(cursel)) cursel.selection.? else null;
        const at = if (range) |sel| cursor_char(root, sel, ed.metrics) else cursel.cursor;
        const deleted = normalized(region(root, at, ed.metrics));
        if (deleted.empty()) continue;
        var mapped = range orelse Selection.from_cursor(&at);
        if (direction == .forward and is_forward(mapped)) {
            if (range != null and deleted.end.eql(buffer_end(root, ed.metrics))) insert_newline = true;
            mapped.end = next_boundary(root, mapped.end, ed.metrics);
        }
        cursel.selection = deleted;
        const before = root;
        root = try ed.delete_selection(root, cursel, b.allocator);
        if (range != null and mapped.nudge_delete(.delete(deleted, before, root, ed.metrics)))
            set_range(root, cursel, mapped, ed.metrics);
    };
    if (insert_newline) {
        const end = buffer_end(root, ed.metrics);
        _, _, root = try root.insert_chars(end.row, end.col, "\n", b.allocator, ed.metrics);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (has_range(cursel)) {
            var sel = cursel.selection.?;
            if (!is_forward(sel) or !sel.end.eql(end)) continue;
            sel.end = buffer_end(root, ed.metrics);
            set_range(root, cursel, sel, ed.metrics);
        };
    }
    try ed.update_buf(root, now);
    ed.clamp(now);
}

fn char_backward_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    return .{ .begin = prev_boundary(root, at, metrics), .end = at };
}

fn char_forward_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    return .{ .begin = at, .end = next_boundary(root, at, metrics) };
}

fn word_backward_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    return .{ .begin = normalized(word_move(root, .from_cursor(&at), 1, .prev_word_start, metrics)).begin, .end = at };
}

fn word_forward_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    return .{ .begin = at, .end = normalized(word_move(root, .from_cursor(&at), 1, .next_word_end, metrics)).end };
}

fn line_start_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    const first: Cursor = .{ .row = at.row };
    const head: Cursor = if (at.eql(first) and at.row > 0)
        .{ .row = at.row - 1, .col = root.line_width(at.row - 1, metrics) catch 0 }
    else if (first_nonwhitespace_target(root, at.row, metrics)) |pos|
        if (at.right_of(pos)) pos else first
    else
        first;
    return .{ .begin = head, .end = at };
}

fn line_end_region(root: Buffer.Root, at: Cursor, metrics: Buffer.Metrics) Selection {
    const end: Cursor = .{ .row = at.row, .col = root.line_width(at.row, metrics) catch 0 };
    return .{ .begin = at, .end = if (at.eql(end)) line_start_pos(root, at.row + 1, metrics) else end };
}

fn insert_before_range(_: Buffer.Root, sel: Selection, _: Buffer.Metrics) error{Stop}!Selection {
    return to_insert_before(sel);
}

fn insert_after_range(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) error{Stop}!Selection {
    return to_insert_after(root, sel, metrics);
}

fn open_line(ctx: command.Context, direction: Direction) command.Result {
    state().insert_entry = .insert;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = normalized(range_of(root, cursel, ed.metrics));
        cursel.selection = null;
        cursel.cursor = if (direction == .forward) prev_boundary(root, sel.end, ed.metrics) else sel.begin;
    };
    try command.executeName(if (direction == .forward) "smart_insert_line_after" else "smart_insert_line_before", ctx);
}

fn sorted_cursels(ed: *Editor, root: Buffer.Root) ![]*CurSel {
    var list: std.ArrayList(*CurSel) = .empty;
    errdefer list.deinit(ed.allocator);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| try list.append(ed.allocator, cursel);
    const Context = struct {
        root: Buffer.Root,
        metrics: Buffer.Metrics,
        fn less(self: @This(), a: *CurSel, b: *CurSel) bool {
            return normalized(range_of(self.root, b, self.metrics)).begin.right_of(normalized(range_of(self.root, a, self.metrics)).begin);
        }
    };
    std.mem.sort(*CurSel, list.items, Context{ .root = root, .metrics = ed.metrics }, Context.less);
    return list.toOwnedSlice(ed.allocator);
}

fn yank_ranges(ed: *Editor, root: Buffer.Root) !usize {
    const cursels = try sorted_cursels(ed, root);
    defer ed.allocator.free(cursels);
    const clipboard = tui.clipboard();
    clipboard.start_group();
    var count: usize = 0;
    for (cursels) |cursel| {
        const sel = normalized(range_of(root, cursel, ed.metrics));
        if (sel.empty()) continue;
        clipboard.add_chunk(try Editor.copy_selection(root, sel, clipboard.allocator, ed.metrics));
        count += 1;
    }
    return count;
}

fn yank_values(ed: *Editor) ?[]const tui.Clipboard.Entry {
    const values = tui.clipboard().get_group(0);
    if (values.len > 0) return values;
    ed.logger.print("paste: nothing to paste", .{});
    return null;
}

fn repeated(allocator: Allocator, text: []const u8, count: usize) ![]u8 {
    const out = try allocator.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

fn insert_range(ed: *Editor, root: Buffer.Root, cursel: *CurSel, pos: Cursor, text: []const u8, direction_of: Selection, allocator: Allocator) !Buffer.Root {
    var end = pos;
    end.row, end.col, const root_ = try root.insert_chars(pos.row, pos.col, text, allocator, ed.metrics);
    ed.nudge_insert(.insert(.{ .begin = pos, .end = end }, root, root_, ed.metrics), cursel, text.len);
    const range: Selection = .{ .begin = pos, .end = end };
    set_range(root_, cursel, if (is_forward(direction_of) or direction_of.empty()) range else reversed(range), ed.metrics);
    return root_;
}

const Paste = enum { before, after };

fn paste_pos(root: Buffer.Root, sel: Selection, paste: Paste, linewise: bool, metrics: Buffer.Metrics) Cursor {
    const range = normalized(sel);
    if (!linewise) return if (paste == .before) range.begin else range.end;
    if (paste == .before) return .{ .row = range.begin.row };
    const last_row = if (range.empty()) range.end.row else prev_boundary(root, range.end, metrics).row;
    return if (last_row + 1 < root.lines()) .{ .row = last_row + 1 } else buffer_end(root, metrics);
}

fn paste_ranges(ctx: command.Context, paste: Paste) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const values = yank_values(ed) orelse return;
    const count = repeat_of(ctx);
    const linewise = for (values) |value| {
        if (std.mem.endsWith(u8, value.text, "\n")) break true;
    } else false;
    const cursels = try sorted_cursels(ed, try ed.buf_root());
    defer ed.allocator.free(cursels);
    const b = try ed.buf_for_update();
    var root = b.root;
    for (cursels, 0..) |cursel, i| {
        const value = values[@min(i, values.len - 1)].text;
        if (value.len == 0) continue;
        const text = try repeated(ed.allocator, value, count);
        defer ed.allocator.free(text);
        const sel = range_of(root, cursel, ed.metrics);
        root = try insert_range(ed, root, cursel, paste_pos(root, sel, paste, linewise, ed.metrics), text, sel, b.allocator);
    }
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn replace_with_values(ctx: command.Context) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const values = yank_values(ed) orelse return;
    const count = repeat_of(ctx);
    const cursels = try sorted_cursels(ed, try ed.buf_root());
    defer ed.allocator.free(cursels);
    const b = try ed.buf_for_update();
    var root = b.root;
    var i: usize = 0;
    for (cursels) |cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        if (sel.empty()) continue;
        const text = try repeated(ed.allocator, values[@min(i, values.len - 1)].text, count);
        defer ed.allocator.free(text);
        i += 1;
        root = try replace_range(ed, root, cursel, sel, text, b.allocator);
    }
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn replace_range(ed: *Editor, root: Buffer.Root, cursel: *CurSel, sel: Selection, text: []const u8, allocator: Allocator) !Buffer.Root {
    cursel.selection = normalized(sel);
    const root_ = try ed.delete_selection(root, cursel, allocator);
    return if (text.len > 0) insert_range(ed, root_, cursel, cursel.cursor, text, sel, allocator) else root_;
}

fn grapheme_count(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) usize {
    const range = normalized(sel);
    var pos = range.begin;
    var count: usize = 0;
    while (range.end.right_of(pos)) : (count += 1) pos = next_boundary(root, pos, metrics);
    return count;
}

fn replace_with_character(ctx: command.Context) command.Result {
    var char: []const u8 = undefined;
    if (!try ctx.args.match(.{tp.extract(&char)})) return error.InvalidReplaceWithCharacterArgument;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        if (sel.empty()) continue;
        const text = try repeated(ed.allocator, char, grapheme_count(root, sel, ed.metrics));
        defer ed.allocator.free(text);
        root = try replace_range(ed, root, cursel, sel, text, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const CaseTransform = *const fn (allocator: Allocator, text: []const u8) Buffer.unicode.TransformError![]u8;

fn change_case(ctx: command.Context, transform: CaseTransform) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = range_of(root, cursel, ed.metrics);
        if (sel.empty()) continue;
        const text = try Editor.copy_selection(root, normalized(sel), ed.allocator, ed.metrics);
        defer ed.allocator.free(text);
        const changed = try transform(ed.allocator, text);
        defer ed.allocator.free(changed);
        if (std.mem.eql(u8, text, changed)) continue;
        root = try replace_range(ed, root, cursel, sel, changed, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const Shift = enum { indent, unindent };

const LeadingSpace = struct { chars: usize, end: Cursor, blank: bool };

fn leading_space(root: Buffer.Root, row: usize, limit: ?usize, tab_width: usize, metrics: Buffer.Metrics) LeadingSpace {
    var pos: Cursor = .{ .row = row };
    var chars: usize = 0;
    var width: usize = 0;
    while (char_at(root, pos, metrics)) |char| {
        if (limit) |max| if (width >= max) break;
        if (std.mem.eql(u8, char, " ")) {
            width += 1;
        } else if (std.mem.eql(u8, char, "\t")) {
            width = (width / tab_width + 1) * tab_width;
        } else return .{ .chars = chars, .end = pos, .blank = std.mem.eql(u8, char, "\n") };
        chars += 1;
        pos = next_boundary(root, pos, metrics);
    }
    return .{ .chars = chars, .end = pos, .blank = limit == null };
}

fn shifted_rows(ed: *Editor, root: Buffer.Root) ![]usize {
    var rows: std.ArrayList(usize) = .empty;
    errdefer rows.deinit(ed.allocator);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const range = normalized(range_of(root, cursel, ed.metrics));
        const last = if (range.empty()) range.end.row else prev_boundary(root, range.end, ed.metrics).row;
        for (range.begin.row..last + 1) |row| try rows.append(ed.allocator, row);
    };
    std.mem.sort(usize, rows.items, {}, std.sort.asc(usize));
    var unique: usize = 0;
    for (rows.items) |row| {
        if (unique > 0 and rows.items[unique - 1] == row) continue;
        rows.items[unique] = row;
        unique += 1;
    }
    rows.shrinkRetainingCapacity(unique);
    return rows.toOwnedSlice(ed.allocator);
}

fn map_shift(pos: *Cursor, row: usize, shift: Shift, len: usize, stays_at_start: bool) void {
    if (pos.row != row) return;
    switch (shift) {
        .indent => if (pos.col > 0 or !stays_at_start) {
            pos.col += len;
        },
        .unindent => pos.col -= @min(pos.col, len),
    }
}

fn shift_lines(ctx: command.Context, shift: Shift) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const count = repeat_of(ctx);
    const b = try ed.buf_for_update();
    var root = b.root;
    const rows = try shifted_rows(ed, root);
    defer ed.allocator.free(rows);
    const ranges = try ed.allocator.alloc(?Selection, ed.cursels.items.len);
    defer ed.allocator.free(ranges);
    for (ed.cursels.items, ranges) |*cursel_, *range| {
        range.* = null;
        const cursel = &(cursel_.* orelse continue);
        const sel = range_of(root, cursel, ed.metrics);
        range.* = .{ .begin = sel.begin.to_pos(root, ed.metrics), .end = sel.end.to_pos(root, ed.metrics) };
    }
    const width = ed.indent_size * count;
    for (rows) |row| {
        var len: usize = 0;
        switch (shift) {
            .indent => {
                const space = leading_space(root, row, null, ed.tab_width, ed.metrics);
                if (space.blank) continue;
                const text = if (ed.indent_mode == .tabs)
                    try repeated(ed.allocator, "\t", count)
                else
                    try repeated(ed.allocator, " ", width - space.chars % ed.indent_size);
                defer ed.allocator.free(text);
                _, _, root = try root.insert_chars(row, 0, text, b.allocator, ed.metrics);
                len = text.len;
            },
            .unindent => {
                const space = leading_space(root, row, width, ed.tab_width, ed.metrics);
                if (space.chars == 0) continue;
                root = try root.delete_range(.{ .begin = .{ .row = row }, .end = space.end }, b.allocator, null, ed.metrics);
                len = space.chars;
            },
        }
        for (ranges) |*range_| if (range_.*) |*range| {
            const forward = !range.begin.right_of(range.end);
            map_shift(&range.begin, row, shift, len, !forward);
            map_shift(&range.end, row, shift, len, forward and !range.empty());
        };
    }
    for (ed.cursels.items, ranges) |*cursel_, range_| if (cursel_.*) |*cursel| if (range_) |range| {
        set_range(root, cursel, .{ .begin = range.begin.from_pos(root, ed.metrics), .end = range.end.from_pos(root, ed.metrics) }, ed.metrics);
    };
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const Join = struct { row: usize, skip: usize, space: bool };

const JoinSelect = enum { ranges, spaces };

const Assoc = enum { before, after };

fn skip_blanks(root: Buffer.Root, pos: Cursor, metrics: Buffer.Metrics) Cursor {
    var at = pos;
    while (char_at(root, at, metrics)) |char| {
        if (!std.mem.eql(u8, char, " ") and !std.mem.eql(u8, char, "\t")) break;
        at = next_boundary(root, at, metrics);
    }
    return at;
}

fn skip_prefix(root: Buffer.Root, pos: Cursor, prefix: []const u8, metrics: Buffer.Metrics) ?Cursor {
    var at = pos;
    var i: usize = 0;
    while (i < prefix.len) {
        const char = char_at(root, at, metrics) orelse return null;
        if (!std.mem.startsWith(u8, prefix[i..], char)) return null;
        i += char.len;
        at = next_boundary(root, at, metrics);
    }
    return at;
}

fn collect_joins(ed: *Editor, root: Buffer.Root, comment: ?[]const u8) ![]Join {
    var joins: std.ArrayList(Join) = .empty;
    errdefer joins.deinit(ed.allocator);
    const end_row = last_line(root, ed.metrics);
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const range = normalized(range_of(root, cursel, ed.metrics));
        const first = range.begin.row;
        var last = if (range.empty()) range.end.row else prev_boundary(root, range.end, ed.metrics).row;
        if (first == last) last += 1;
        last = @min(last, end_row);
        if (last <= first) continue;
        var in_comment = if (comment) |token|
            skip_prefix(root, skip_blanks(root, .{ .row = first }, ed.metrics), token, ed.metrics) != null
        else
            false;
        for (first..last) |row| {
            var skip = skip_blanks(root, .{ .row = row + 1 }, ed.metrics);
            if (comment) |token| if (skip_prefix(root, skip, token, ed.metrics)) |after| {
                if (in_comment) skip = skip_blanks(root, after, ed.metrics) else in_comment = true;
            };
            const char = char_at(root, skip, ed.metrics);
            const blank = char == null or std.mem.eql(u8, char.?, "\n");
            try joins.append(ed.allocator, .{ .row = row, .skip = skip.to_pos(root, ed.metrics).col, .space = !blank });
        }
    };
    std.mem.sort(Join, joins.items, {}, struct {
        fn less(_: void, a: Join, b: Join) bool {
            return a.row < b.row;
        }
    }.less);
    var unique: usize = 0;
    for (joins.items) |join| {
        if (unique > 0 and joins.items[unique - 1].row == join.row) continue;
        joins.items[unique] = join;
        unique += 1;
    }
    joins.shrinkRetainingCapacity(unique);
    return joins.toOwnedSlice(ed.allocator);
}

fn map_join(pos: *Cursor, join: Join, eol: usize, assoc: Assoc) void {
    if (pos.row < join.row or (pos.row == join.row and pos.col < eol)) return;
    const space: usize = if (join.space) 1 else 0;
    if (pos.row == join.row) {
        pos.col = eol;
    } else if (pos.row == join.row + 1 and pos.col < join.skip) {
        pos.* = .{ .row = join.row, .col = eol + if (assoc == .after) space else 0 };
    } else if (pos.row == join.row + 1) {
        pos.* = .{ .row = join.row, .col = eol + space + pos.col - join.skip };
    } else {
        pos.row -= 1;
    }
}

fn edge_assoc(edge: Cursor, other: Cursor) Assoc {
    return if (edge.right_of(other)) .before else .after;
}

fn join_lines(ctx: command.Context, select: JoinSelect) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    const comment = if (ed.file_type) |file_type| file_type.comment else null;
    const joins = try collect_joins(ed, root, comment);
    defer ed.allocator.free(joins);
    if (joins.len == 0) return;
    const ranges = try ed.allocator.alloc(?Selection, ed.cursels.items.len);
    defer ed.allocator.free(ranges);
    for (ed.cursels.items, ranges) |*cursel_, *range| {
        range.* = null;
        const cursel = &(cursel_.* orelse continue);
        const sel = range_of(root, cursel, ed.metrics);
        range.* = .{ .begin = sel.begin.to_pos(root, ed.metrics), .end = sel.end.to_pos(root, ed.metrics) };
    }
    const assocs = try ed.allocator.alloc([2]Assoc, ranges.len);
    defer ed.allocator.free(assocs);
    for (ranges, assocs) |range_, *assoc| if (range_) |range| {
        assoc.* = .{ edge_assoc(range.begin, range.end), edge_assoc(range.end, range.begin) };
    };
    var spaces: std.ArrayList(Cursor) = .empty;
    defer spaces.deinit(ed.allocator);
    var i = joins.len;
    while (i > 0) {
        i -= 1;
        const join = joins[i];
        const line_end: Cursor = .{ .row = join.row, .col = try root.line_width(join.row, ed.metrics) };
        const eol = line_end.to_pos(root, ed.metrics).col;
        const next = (Cursor{ .row = join.row + 1, .col = join.skip }).from_pos(root, ed.metrics);
        root = try root.delete_range(.{ .begin = line_end, .end = next }, b.allocator, null, ed.metrics);
        if (join.space)
            _, _, root = try root.insert_chars(join.row, line_end.col, " ", b.allocator, ed.metrics);
        for (ranges, assocs) |*range_, assoc| if (range_.*) |*range| {
            map_join(&range.begin, join, eol, assoc[0]);
            map_join(&range.end, join, eol, assoc[1]);
        };
        for (spaces.items) |*space| map_join(space, join, eol, .after);
        if (join.space) try spaces.append(ed.allocator, .{ .row = join.row, .col = eol });
    }
    if (select == .spaces and spaces.items.len > 0) {
        ed.cursels.clearRetainingCapacity();
        for (spaces.items) |space|
            (try ed.cursels.addOne(ed.allocator)).* = .{ .cursor = space.from_pos(root, ed.metrics) };
    } else {
        for (ed.cursels.items, ranges) |*cursel_, range_| if (cursel_.*) |*cursel| if (range_) |range| {
            set_range(root, cursel, .{ .begin = range.begin.from_pos(root, ed.metrics), .end = range.end.from_pos(root, ed.metrics) }, ed.metrics);
        };
    }
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn map_edit(pos: *Cursor, row: usize, at: usize, removed: usize, inserted: usize, assoc: Assoc) void {
    if (pos.row != row or pos.col < at) return;
    if (removed == 0) {
        if (pos.col > at or assoc == .after) pos.col += inserted;
    } else if (pos.col < at + removed) {
        pos.col = at;
    } else {
        pos.col = pos.col - removed + inserted;
    }
}

fn toggle_line_comments(ctx: command.Context) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const b = try ed.buf_for_update();
    var root = b.root;
    const token = (if (ed.file_type) |file_type| file_type.comment else null) orelse "#";
    const rows = try shifted_rows(ed, root);
    defer ed.allocator.free(rows);
    var commented = true;
    var min: usize = std.math.maxInt(usize);
    var margin: usize = 1;
    for (rows) |row| {
        const space = leading_space(root, row, null, ed.tab_width, ed.metrics);
        if (space.blank) continue;
        min = @min(min, space.chars);
        const after = skip_prefix(root, space.end, token, ed.metrics) orelse {
            commented = false;
            continue;
        };
        const next = char_at(root, after, ed.metrics);
        if (next == null or !std.mem.eql(u8, next.?, " ")) margin = 0;
    }
    const ranges = try ed.allocator.alloc(?Selection, ed.cursels.items.len);
    defer ed.allocator.free(ranges);
    const assocs = try ed.allocator.alloc([2]Assoc, ranges.len);
    defer ed.allocator.free(assocs);
    for (ed.cursels.items, ranges, assocs) |*cursel_, *range, *assoc| {
        range.* = null;
        const cursel = &(cursel_.* orelse continue);
        const sel = range_of(root, cursel, ed.metrics);
        const begin = sel.begin.to_pos(root, ed.metrics);
        const end = sel.end.to_pos(root, ed.metrics);
        range.* = .{ .begin = begin, .end = end };
        assoc.* = .{ edge_assoc(begin, end), edge_assoc(end, begin) };
    }
    const comment = try std.fmt.allocPrint(ed.allocator, "{s} ", .{token});
    defer ed.allocator.free(comment);
    for (rows) |row| {
        const space = leading_space(root, row, null, ed.tab_width, ed.metrics);
        if (space.blank) continue;
        const at = if (commented) space.chars else min;
        const removed = if (commented) token.len + margin else 0;
        const inserted = if (commented) 0 else comment.len;
        const pos = (Cursor{ .row = row, .col = at }).from_pos(root, ed.metrics);
        if (commented) {
            const end = (Cursor{ .row = row, .col = at + removed }).from_pos(root, ed.metrics);
            root = try root.delete_range(.{ .begin = pos, .end = end }, b.allocator, null, ed.metrics);
        } else {
            _, _, root = try root.insert_chars(row, pos.col, comment, b.allocator, ed.metrics);
        }
        for (ranges, assocs) |*range_, assoc| if (range_.*) |*range| {
            map_edit(&range.begin, row, at, removed, inserted, assoc[0]);
            map_edit(&range.end, row, at, removed, inserted, assoc[1]);
        };
    }
    for (ed.cursels.items, ranges) |*cursel_, range_| if (cursel_.*) |*cursel| if (range_) |range| {
        set_range(root, cursel, .{ .begin = range.begin.from_pos(root, ed.metrics), .end = range.end.from_pos(root, ed.metrics) }, ed.metrics);
    };
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

const Yank = enum { yank, no_yank };

fn delete_ranges(ctx: command.Context, yank: Yank) command.Result {
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    if (yank == .yank) _ = try yank_ranges(ed, try ed.buf_root());
    const b = try ed.buf_for_update();
    var root = b.root;
    for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
        const sel = normalized(range_of(root, cursel, ed.metrics));
        if (sel.empty()) continue;
        cursel.selection = sel;
        root = try ed.delete_selection(root, cursel, b.allocator);
    };
    try ed.update_buf(root, ctx.now);
    merge_ranges(ed);
    ed.clamp(ctx.now);
}

fn is_linewise(root: Buffer.Root, sel: Selection, metrics: Buffer.Metrics) bool {
    const range = normalized(sel);
    return range.begin.col == 0 and range.end.row > range.begin.row and
        (range.end.col == 0 or range.end.eql(buffer_end(root, metrics)));
}

fn change_ranges(ctx: command.Context, yank: Yank) command.Result {
    state().insert_entry = .insert;
    const mv = tui.mainview() orelse return;
    const ed = mv.get_active_editor() orelse return;
    const root = try ed.buf_root();
    const linewise = for (ed.cursels.items) |*cursel_| {
        const cursel = &(cursel_.* orelse continue);
        if (!is_linewise(root, range_of(root, cursel, ed.metrics), ed.metrics)) break false;
    } else true;
    try delete_ranges(ctx, yank);
    if (linewise) try open_line(.empty_from(ctx), .backward);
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

    pub fn move_char_left(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_left, .move);
    }
    pub const move_char_left_meta: Meta = .{ .description = "Move left", .arguments = &.{.integer} };

    pub fn move_char_right(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_right, .move);
    }
    pub const move_char_right_meta: Meta = .{ .description = "Move right", .arguments = &.{.integer} };

    pub fn extend_char_left(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_left, .extend);
    }
    pub const extend_char_left_meta: Meta = .{ .description = "Extend left", .arguments = &.{.integer} };

    pub fn extend_char_right(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_right, .extend);
    }
    pub const extend_char_right_meta: Meta = .{ .description = "Extend right", .arguments = &.{.integer} };

    pub fn move_char_left_insert(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_left, .beam);
    }
    pub const move_char_left_insert_meta: Meta = .{ .description = "Move left (insert mode)" };

    pub fn move_char_right_insert(_: *void, ctx: Ctx) Result {
        try char_motion(ctx, char_right, .beam);
    }
    pub const move_char_right_insert_meta: Meta = .{ .description = "Move right (insert mode)" };

    pub fn move_visual_line_up(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .backward, .move);
    }
    pub const move_visual_line_up_meta: Meta = .{ .description = "Move up", .arguments = &.{.integer} };

    pub fn move_visual_line_down(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .forward, .move);
    }
    pub const move_visual_line_down_meta: Meta = .{ .description = "Move down", .arguments = &.{.integer} };

    pub fn extend_visual_line_up(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .backward, .extend);
    }
    pub const extend_visual_line_up_meta: Meta = .{ .description = "Extend up", .arguments = &.{.integer} };

    pub fn extend_visual_line_down(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .forward, .extend);
    }
    pub const extend_visual_line_down_meta: Meta = .{ .description = "Extend down", .arguments = &.{.integer} };

    pub fn move_visual_line_up_insert(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .backward, .beam);
    }
    pub const move_visual_line_up_insert_meta: Meta = .{ .description = "Move up (insert mode)" };

    pub fn move_visual_line_down_insert(_: *void, ctx: Ctx) Result {
        try vertical_motion(ctx, .forward, .beam);
    }
    pub const move_visual_line_down_insert_meta: Meta = .{ .description = "Move down (insert mode)" };

    pub fn move_next_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_word_start, .move);
    }
    pub const move_next_word_start_meta: Meta = .{ .description = "Move next word start", .arguments = &.{.integer} };

    pub fn extend_next_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_word_start, .extend);
    }
    pub const extend_next_word_start_meta: Meta = .{ .description = "Extend next word start", .arguments = &.{.integer} };

    pub fn move_prev_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .prev_word_start, .move);
    }
    pub const move_prev_word_start_meta: Meta = .{ .description = "Move previous word start", .arguments = &.{.integer} };

    pub fn extend_prev_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .prev_word_start, .extend);
    }
    pub const extend_prev_word_start_meta: Meta = .{ .description = "Extend previous word start", .arguments = &.{.integer} };

    pub fn move_next_word_end(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_word_end, .move);
    }
    pub const move_next_word_end_meta: Meta = .{ .description = "Move next word end", .arguments = &.{.integer} };

    pub fn extend_next_word_end(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_word_end, .extend);
    }
    pub const extend_next_word_end_meta: Meta = .{ .description = "Extend next word end", .arguments = &.{.integer} };

    pub fn move_next_long_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_long_word_start, .move);
    }
    pub const move_next_long_word_start_meta: Meta = .{ .description = "Move next long word start", .arguments = &.{.integer} };

    pub fn extend_next_long_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_long_word_start, .extend);
    }
    pub const extend_next_long_word_start_meta: Meta = .{ .description = "Extend next long word start", .arguments = &.{.integer} };

    pub fn move_prev_long_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .prev_long_word_start, .move);
    }
    pub const move_prev_long_word_start_meta: Meta = .{ .description = "Move previous long word start", .arguments = &.{.integer} };

    pub fn extend_prev_long_word_start(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .prev_long_word_start, .extend);
    }
    pub const extend_prev_long_word_start_meta: Meta = .{ .description = "Extend previous long word start", .arguments = &.{.integer} };

    pub fn move_next_long_word_end(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_long_word_end, .move);
    }
    pub const move_next_long_word_end_meta: Meta = .{ .description = "Move next long word end", .arguments = &.{.integer} };

    pub fn extend_next_long_word_end(_: *void, ctx: Ctx) Result {
        try word_motion(ctx, .next_long_word_end, .extend);
    }
    pub const extend_next_long_word_end_meta: Meta = .{ .description = "Extend next long word end", .arguments = &.{.integer} };

    pub fn goto_line_start(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_start_target, .move);
    }
    pub const goto_line_start_meta: Meta = .{ .description = "Go to line start" };

    pub fn extend_to_line_start(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_start_target, .extend);
    }
    pub const extend_to_line_start_meta: Meta = .{ .description = "Extend to line start" };

    pub fn goto_line_end(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_end_target, .move);
    }
    pub const goto_line_end_meta: Meta = .{ .description = "Go to line end" };

    pub fn extend_to_line_end(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_end_target, .extend);
    }
    pub const extend_to_line_end_meta: Meta = .{ .description = "Extend to line end" };

    pub fn goto_first_nonwhitespace(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, first_nonwhitespace_target, .move);
    }
    pub const goto_first_nonwhitespace_meta: Meta = .{ .description = "Go to first non-blank in line" };

    pub fn extend_to_first_nonwhitespace(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, first_nonwhitespace_target, .extend);
    }
    pub const extend_to_first_nonwhitespace_meta: Meta = .{ .description = "Extend to first non-blank in line" };

    pub fn goto_line_start_insert(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_start_target, .beam);
    }
    pub const goto_line_start_insert_meta: Meta = .{ .description = "Go to line start (insert mode)" };

    pub fn goto_line_end_newline_insert(_: *void, ctx: Ctx) Result {
        try line_motion(ctx, line_end_newline_target, .beam);
    }
    pub const goto_line_end_newline_insert_meta: Meta = .{ .description = "Go to line end (insert mode)" };

    pub fn goto_file_start(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, file_start_target, .move);
    }
    pub const goto_file_start_meta: Meta = .{ .description = "Go to line number or file start", .arguments = &.{.integer} };

    pub fn extend_to_file_start(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, file_start_target, .extend);
    }
    pub const extend_to_file_start_meta: Meta = .{ .description = "Extend to line number or file start", .arguments = &.{.integer} };

    pub fn goto_line_helix(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, line_target, .move);
    }
    pub const goto_line_helix_meta: Meta = .{ .description = "Go to line number", .arguments = &.{.integer} };

    pub fn extend_to_line_helix(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, line_target, .extend);
    }
    pub const extend_to_line_helix_meta: Meta = .{ .description = "Extend to line number", .arguments = &.{.integer} };

    pub fn goto_last_line(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, last_line_target, .move);
    }
    pub const goto_last_line_meta: Meta = .{ .description = "Go to last line" };

    pub fn extend_to_last_line(_: *void, ctx: Ctx) Result {
        try goto_motion(ctx, last_line_target, .extend);
    }
    pub const extend_to_last_line_meta: Meta = .{ .description = "Extend to last line" };

    pub fn page_up(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .up, .move);
    }
    pub const page_up_meta: Meta = .{ .description = "Move page up" };

    pub fn page_down(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .down, .move);
    }
    pub const page_down_meta: Meta = .{ .description = "Move page down" };

    pub fn page_cursor_half_up(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .half_up, .move);
    }
    pub const page_cursor_half_up_meta: Meta = .{ .description = "Move half page up" };

    pub fn page_cursor_half_down(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .half_down, .move);
    }
    pub const page_cursor_half_down_meta: Meta = .{ .description = "Move half page down" };

    pub fn extend_page_up(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .up, .extend);
    }
    pub const extend_page_up_meta: Meta = .{ .description = "Extend page up" };

    pub fn extend_page_down(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .down, .extend);
    }
    pub const extend_page_down_meta: Meta = .{ .description = "Extend page down" };

    pub fn extend_page_cursor_half_up(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .half_up, .extend);
    }
    pub const extend_page_cursor_half_up_meta: Meta = .{ .description = "Extend half page up" };

    pub fn extend_page_cursor_half_down(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .half_down, .extend);
    }
    pub const extend_page_cursor_half_down_meta: Meta = .{ .description = "Extend half page down" };

    pub fn page_up_insert(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .up, .beam);
    }
    pub const page_up_insert_meta: Meta = .{ .description = "Move page up (insert mode)" };

    pub fn page_down_insert(_: *void, ctx: Ctx) Result {
        try page_motion(ctx, .down, .beam);
    }
    pub const page_down_insert_meta: Meta = .{ .description = "Move page down (insert mode)" };

    pub fn goto_prev_paragraph(_: *void, ctx: Ctx) Result {
        try paragraph_motion(ctx, prev_paragraph, .move);
    }
    pub const goto_prev_paragraph_meta: Meta = .{ .description = "Go to previous paragraph", .arguments = &.{.integer} };

    pub fn goto_next_paragraph(_: *void, ctx: Ctx) Result {
        try paragraph_motion(ctx, next_paragraph, .move);
    }
    pub const goto_next_paragraph_meta: Meta = .{ .description = "Go to next paragraph", .arguments = &.{.integer} };

    pub fn extend_prev_paragraph(_: *void, ctx: Ctx) Result {
        try paragraph_motion(ctx, prev_paragraph, .extend);
    }
    pub const extend_prev_paragraph_meta: Meta = .{ .description = "Extend to previous paragraph", .arguments = &.{.integer} };

    pub fn extend_next_paragraph(_: *void, ctx: Ctx) Result {
        try paragraph_motion(ctx, next_paragraph, .extend);
    }
    pub const extend_next_paragraph_meta: Meta = .{ .description = "Extend to next paragraph", .arguments = &.{.integer} };

    pub fn extend_line_below(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const repeat = repeat_of(ctx);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            set_range(root, cursel, extend_line_below_range(root, range_of(root, cursel, ed.metrics), repeat, ed.metrics), ed.metrics);
        merge_ranges(ed);
        ed.clamp(ctx.now);
    }
    pub const extend_line_below_meta: Meta = .{ .arguments = &.{.integer}, .description = "Select current line, if already selected, extend to next line" };

    pub fn extend_to_line_bounds(_: *void, ctx: Ctx) Result {
        try object_selection(ctx, line_bounds_range);
    }
    pub const extend_to_line_bounds_meta: Meta = .{ .description = "Extend selection to line bounds" };

    pub fn shrink_to_line_bounds(_: *void, ctx: Ctx) Result {
        try object_selection(ctx, shrink_line_bounds_range);
    }
    pub const shrink_to_line_bounds_meta: Meta = .{ .description = "Shrink selection to line bounds" };

    pub fn select_all_helix(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        ed.cancel_all_selections();
        set_range(root, ed.get_primary(), .{ .begin = .{}, .end = buffer_end(root, ed.metrics) }, ed.metrics);
        ed.clamp(ctx.now);
    }
    pub const select_all_helix_meta: Meta = .{ .description = "Select whole document" };

    pub fn remove_primary_selection(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        var count: usize = 0;
        for (ed.cursels.items) |cursel| {
            if (cursel != null) count += 1;
        }
        if (count < 2) return ed.logger.print("no selections remaining", .{});
        try ed.pop_cursor(ctx);
    }
    pub const remove_primary_selection_meta: Meta = .{ .description = "Remove primary selection" };

    pub fn copy_selection_on_next_line(_: *void, ctx: Ctx) Result {
        try copy_selection_on_line(ctx, .forward);
    }
    pub const copy_selection_on_next_line_meta: Meta = .{ .description = "Copy selection on next line", .arguments = &.{.integer} };

    pub fn copy_selection_on_prev_line(_: *void, ctx: Ctx) Result {
        try copy_selection_on_line(ctx, .backward);
    }
    pub const copy_selection_on_prev_line_meta: Meta = .{ .description = "Copy selection on previous line", .arguments = &.{.integer} };

    pub fn expand_selection_helix(_: *void, ctx: Ctx) Result {
        try flow_selection(ctx, "expand_selection");
    }
    pub const expand_selection_helix_meta: Meta = .{ .description = "Expand selection to parent syntax node" };

    pub fn shrink_selection_helix(_: *void, ctx: Ctx) Result {
        try flow_selection(ctx, "shrink_selection");
    }
    pub const shrink_selection_helix_meta: Meta = .{ .description = "Shrink selection to previously expanded syntax node" };

    pub fn select_prev_sibling_helix(_: *void, ctx: Ctx) Result {
        try flow_selection(ctx, "select_prev_sibling");
    }
    pub const select_prev_sibling_helix_meta: Meta = .{ .description = "Select previous sibling node" };

    pub fn select_next_sibling_helix(_: *void, ctx: Ctx) Result {
        try flow_selection(ctx, "select_next_sibling");
    }
    pub const select_next_sibling_helix_meta: Meta = .{ .description = "Select next sibling node" };

    pub fn extend_search_next(_: *void, ctx: Ctx) Result {
        try extend_search(ctx, .forward);
    }
    pub const extend_search_next_meta: Meta = .{ .description = "Add next search match to selection" };

    pub fn extend_search_prev(_: *void, ctx: Ctx) Result {
        try extend_search(ctx, .backward);
    }
    pub const extend_search_prev_meta: Meta = .{ .description = "Add previous search match to selection" };

    pub fn insert_mode(_: *void, ctx: Ctx) Result {
        state().insert_entry = .insert;
        try object_selection(ctx, insert_before_range);
    }
    pub const insert_mode_meta: Meta = .{ .description = "Insert before selection" };

    pub fn append_mode(_: *void, ctx: Ctx) Result {
        state().insert_entry = .append;
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        const end = buffer_end(root, ed.metrics);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = normalized(range_of(root, cursel, ed.metrics));
            if (sel.empty() or !sel.end.eql(end)) continue;
            const b = try ed.buf_for_update();
            _, _, const root_ = try b.root.insert_chars(end.row, end.col, "\n", b.allocator, ed.metrics);
            try ed.update_buf(root_, ctx.now);
            break;
        };
        try object_selection(ctx, insert_after_range);
    }
    pub const append_mode_meta: Meta = .{ .description = "Append after selection" };

    pub fn insert_at_line_start(_: *void, ctx: Ctx) Result {
        state().insert_entry = .insert;
        try line_motion(ctx, line_indent_target, .beam);
    }
    pub const insert_at_line_start_meta: Meta = .{ .description = "Insert at start of line" };

    pub fn insert_at_line_end(_: *void, ctx: Ctx) Result {
        state().insert_entry = .insert;
        try line_motion(ctx, line_end_newline_target, .beam);
    }
    pub const insert_at_line_end_meta: Meta = .{ .description = "Insert at end of line" };

    pub fn open_below(_: *void, ctx: Ctx) Result {
        try open_line(ctx, .forward);
    }
    pub const open_below_meta: Meta = .{ .description = "Open new line below selection" };

    pub fn open_above(_: *void, ctx: Ctx) Result {
        try open_line(ctx, .backward);
    }
    pub const open_above_meta: Meta = .{ .description = "Open new line above selection" };

    pub fn normal_mode(_: *void, ctx: Ctx) Result {
        const entry = state().insert_entry;
        state().insert_entry = .insert;
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        const root = try ed.buf_root();
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            set_range(root, cursel, from_insert(root, range_of(root, cursel, ed.metrics), entry, ed.metrics), ed.metrics);
        merge_ranges(ed);
        ed.clamp(ctx.now);
    }
    pub const normal_mode_meta: Meta = .{ .description = "Leave insert mode" };

    pub fn insert_char(_: *void, ctx: Ctx) Result {
        var text: []const u8 = undefined;
        var insert_command: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&text), tp.extract(&insert_command) }))
            return error.InvalidInsertCharArgument;
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (!fits_beams(ed, try ed.buf_root())) return insert_at_heads(ed, text, ctx.now);
        const name = try ed.allocator.dupe(u8, insert_command);
        defer ed.allocator.free(name);
        const chars = try ed.allocator.dupe(u8, text);
        defer ed.allocator.free(chars);
        try run_on_beams(ed, name, .fmt(.{chars}));
    }
    pub const insert_char_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn insert_newline(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (fits_beams(ed, try ed.buf_root())) return run_on_beams(ed, "smart_insert_line", .empty());
        try insert_at_heads(ed, "\n", ctx.now);
    }
    pub const insert_newline_meta: Meta = .{ .description = "Insert newline" };

    pub fn smart_insert_pair_helix(_: *void, ctx: Ctx) Result {
        try insert_pair(ctx, "smart_insert_pair", .open);
    }
    pub const smart_insert_pair_helix_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn smart_insert_pair_close_helix(_: *void, ctx: Ctx) Result {
        try insert_pair(ctx, "smart_insert_pair_close", .close);
    }
    pub const smart_insert_pair_close_helix_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn insert_tab(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        var spaces: [16]u8 = @splat(' ');
        try insert_at_heads(ed, if (ed.indent_mode == .tabs) "\t" else spaces[0..@min(ed.indent_size, spaces.len)], ctx.now);
    }
    pub const insert_tab_meta: Meta = .{ .description = "Insert indentation" };

    pub fn delete_char_backward(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (fits_beams(ed, try ed.buf_root())) return run_on_beams(ed, "smart_delete_backward", .empty());
        try delete_at_heads(ed, char_backward_region, .backward, ctx.now);
    }
    pub const delete_char_backward_meta: Meta = .{ .description = "Delete previous char" };

    pub fn delete_char_forward(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        if (fits_beams(ed, try ed.buf_root())) return run_on_beams(ed, "delete_forward", .empty());
        try delete_at_heads(ed, char_forward_region, .forward, ctx.now);
    }
    pub const delete_char_forward_meta: Meta = .{ .description = "Delete next char" };

    pub fn delete_word_backward(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try delete_at_heads(ed, word_backward_region, .backward, ctx.now);
    }
    pub const delete_word_backward_meta: Meta = .{ .description = "Delete previous word" };

    pub fn delete_word_forward(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try delete_at_heads(ed, word_forward_region, .forward, ctx.now);
    }
    pub const delete_word_forward_meta: Meta = .{ .description = "Delete next word" };

    pub fn kill_to_line_start(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try delete_at_heads(ed, line_start_region, .backward, ctx.now);
    }
    pub const kill_to_line_start_meta: Meta = .{ .description = "Delete till start of line" };

    pub fn kill_to_line_end(_: *void, ctx: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        try delete_at_heads(ed, line_end_region, .forward, ctx.now);
    }
    pub const kill_to_line_end_meta: Meta = .{ .description = "Delete till end of line" };

    pub fn delete_selection(_: *void, ctx: Ctx) Result {
        try delete_ranges(ctx, .yank);
    }
    pub const delete_selection_meta: Meta = .{ .description = "Delete selection" };

    pub fn delete_selection_noyank(_: *void, ctx: Ctx) Result {
        try delete_ranges(ctx, .no_yank);
    }
    pub const delete_selection_noyank_meta: Meta = .{ .description = "Delete selection without yanking" };

    pub fn change_selection(_: *void, ctx: Ctx) Result {
        try change_ranges(ctx, .yank);
    }
    pub const change_selection_meta: Meta = .{ .description = "Change selection" };

    pub fn change_selection_noyank(_: *void, ctx: Ctx) Result {
        try change_ranges(ctx, .no_yank);
    }
    pub const change_selection_noyank_meta: Meta = .{ .description = "Change selection without yanking" };

    pub fn select_to_char_left_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .backward, .to, .move);
    }
    pub const select_to_char_left_helix_meta: Meta = .{ .description = "Select to char left" };

    pub fn select_till_char_left_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .backward, .till, .move);
    }
    pub const select_till_char_left_helix_meta: Meta = .{ .description = "Select until char left" };

    pub fn extend_to_char_left_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .backward, .to, .extend);
    }
    pub const extend_to_char_left_helix_meta: Meta = .{ .description = "Extend Selection to char left" };

    pub fn extend_till_char_left_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .backward, .till, .extend);
    }
    pub const extend_till_char_left_helix_meta: Meta = .{ .description = "Extend Selection until char left" };

    pub fn select_till_char_right_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .forward, .till, .move);
    }
    pub const select_till_char_right_helix_meta: Meta = .{ .description = "Select until char right" };

    pub fn select_to_char_right_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .forward, .to, .move);
    }
    pub const select_to_char_right_helix_meta: Meta = .{ .description = "Select to char right" };

    pub fn extend_till_char_right_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .forward, .till, .extend);
    }
    pub const extend_till_char_right_helix_meta: Meta = .{ .description = "Extend Selection until char right" };

    pub fn extend_to_char_right_helix(_: *void, ctx: Ctx) Result {
        try find_char(ctx, .forward, .to, .extend);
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

    pub fn yank(_: *void, _: Ctx) Result {
        const mv = tui.mainview() orelse return;
        const ed = mv.get_active_editor() orelse return;
        ed.logger.print("yanked {d} selections", .{try yank_ranges(ed, try ed.buf_root())});
    }
    pub const yank_meta: Meta = .{ .description = "Yank selection" };

    pub fn paste_after(_: *void, ctx: Ctx) Result {
        try paste_ranges(ctx, .after);
    }
    pub const paste_after_meta: Meta = .{ .description = "Paste after selection", .arguments = &.{.integer} };

    pub fn paste_before(_: *void, ctx: Ctx) Result {
        try paste_ranges(ctx, .before);
    }
    pub const paste_before_meta: Meta = .{ .description = "Paste before selection", .arguments = &.{.integer} };

    pub fn replace_with_yanked(_: *void, ctx: Ctx) Result {
        try replace_with_values(ctx);
    }
    pub const replace_with_yanked_meta: Meta = .{ .description = "Replace selection with yanked text", .arguments = &.{.integer} };

    pub fn replace_with_character_helix(_: *void, ctx: Ctx) Result {
        try replace_with_character(ctx);
    }
    pub const replace_with_character_helix_meta: Meta = .{ .description = "Replace with character", .arguments = &.{.string} };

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

    pub fn indent_helix(_: *void, ctx: Ctx) Result {
        try shift_lines(ctx, .indent);
    }
    pub const indent_helix_meta: Meta = .{ .description = "Indent selection", .arguments = &.{.integer} };

    pub fn unindent_helix(_: *void, ctx: Ctx) Result {
        try shift_lines(ctx, .unindent);
    }
    pub const unindent_helix_meta: Meta = .{ .description = "Unindent selection", .arguments = &.{.integer} };

    pub fn join_selections(_: *void, ctx: Ctx) Result {
        try join_lines(ctx, .ranges);
    }
    pub const join_selections_meta: Meta = .{ .description = "Join lines inside selection" };

    pub fn join_selections_space(_: *void, ctx: Ctx) Result {
        try join_lines(ctx, .spaces);
    }
    pub const join_selections_space_meta: Meta = .{ .description = "Join lines inside selection and select the inserted spaces" };

    pub fn toggle_comments_helix(_: *void, ctx: Ctx) Result {
        try toggle_line_comments(ctx);
    }
    pub const toggle_comments_helix_meta: Meta = .{ .description = "Toggle line comments" };

    pub fn switch_case_helix(_: *void, ctx: Ctx) Result {
        try change_case(ctx, Buffer.unicode.toggle_case);
    }
    pub const switch_case_helix_meta: Meta = .{ .description = "Switch the case of each character" };

    pub fn switch_to_lowercase(_: *void, ctx: Ctx) Result {
        try change_case(ctx, Buffer.unicode.to_lower);
    }
    pub const switch_to_lowercase_meta: Meta = .{ .description = "Switch to lowercase" };

    pub fn switch_to_uppercase(_: *void, ctx: Ctx) Result {
        try change_case(ctx, Buffer.unicode.to_upper);
    }
    pub const switch_to_uppercase_meta: Meta = .{ .description = "Switch to uppercase" };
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

const private = @This();
// exports for unittests
pub const test_internal = struct {
    pub const insert_replace_selection = private.insert_replace_selection;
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
