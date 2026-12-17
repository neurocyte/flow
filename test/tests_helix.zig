const std = @import("std");
const Buffer = @import("Buffer");
const Cursor = @import("Buffer").Cursor;

const helix = @import("tui").exports.mode.helix;
const Editor = @import("tui").exports.editor.Editor;

const a = std.testing.allocator;

fn metrics() Buffer.Metrics {
    return .{
        .ctx = undefined,
        .egc_length = struct {
            fn f(_: Buffer.Metrics, _: []const u8, colcount: *usize, _: usize) usize {
                colcount.* = 1;
                return 1;
            }
        }.f,
        .egc_chunk_width = struct {
            fn f(_: Buffer.Metrics, chunk_: []const u8, _: usize) usize {
                return chunk_.len;
            }
        }.f,
        .egc_last = struct {
            fn f(_: Buffer.Metrics, _: []const u8) []const u8 {
                @panic("not implemented");
            }
        }.f,
        .tab_width = 8,
    };
}
var eol_mode: Buffer.EolMode = .lf;
var sanitized: bool = false;

test "surround_add nudges other cursors by the inserted brackets only" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string("foo bar baz\n", &eol_mode, &sanitized), now);

    const sel: Buffer.Selection = .{ .begin = .{ .row = 0, .col = 4 }, .end = .{ .row = 0, .col = 7 } };
    _, const enclosed, const nudges = try helix.test_internal.surround_add(buffer.root, sel, "(", ")", buffer.allocator, metrics());

    var inside: Cursor = .{ .row = 0, .col = 5 };
    for (nudges) |nudge| inside.nudge_insert(nudge);
    try std.testing.expectEqual(6, inside.col);

    var after: Cursor = .{ .row = 0, .col = 9 };
    for (nudges) |nudge| after.nudge_insert(nudge);
    try std.testing.expectEqual(11, after.col);

    try std.testing.expectEqual(4, enclosed.begin.col);
    try std.testing.expectEqual(9, enclosed.end.col);
}

const layer_doc = "hello world\nfoo\n";

fn pos(row: usize, col: usize) Cursor {
    return .{ .row = row, .col = col, .target = col };
}

fn range(begin: Cursor, end: Cursor) Buffer.Selection {
    return .{ .begin = begin, .end = end };
}

fn expect_range(expected: Buffer.Selection, actual: Buffer.Selection) !void {
    try std.testing.expect(expected.begin.eql(actual.begin));
    try std.testing.expect(expected.end.eql(actual.end));
}

fn layer_buffer() !*Buffer {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    buffer.update(try buffer.load_from_string(layer_doc, &eol_mode, &sanitized), now);
    return buffer;
}

test "helix range_of" {
    const buffer = try layer_buffer();
    defer buffer.deinit();
    const h = helix.test_internal;
    const root = buffer.root;
    try expect_range(range(pos(0, 4), pos(0, 5)), h.range_of(root, &.{ .cursor = pos(0, 4) }, metrics()));
    try expect_range(range(pos(0, 11), pos(1, 0)), h.range_of(root, &.{ .cursor = pos(0, 11) }, metrics()));
    try expect_range(range(pos(2, 0), pos(2, 0)), h.range_of(root, &.{ .cursor = pos(2, 0) }, metrics()));
    try expect_range(range(pos(0, 5), pos(0, 2)), h.range_of(root, &.{ .cursor = pos(0, 2), .selection = .{ .begin = pos(0, 5), .end = pos(0, 2) } }, metrics()));
    try expect_range(range(pos(0, 3), pos(0, 4)), h.range_of(root, &.{ .cursor = pos(0, 3), .selection = .{ .begin = pos(0, 3), .end = pos(0, 3) } }, metrics()));
}

test "helix cursor_char" {
    const buffer = try layer_buffer();
    defer buffer.deinit();
    const h = helix.test_internal;
    const root = buffer.root;
    try std.testing.expect(pos(0, 4).eql(h.cursor_char(root, range(pos(0, 2), pos(0, 5)), metrics())));
    try std.testing.expect(pos(0, 2).eql(h.cursor_char(root, range(pos(0, 5), pos(0, 2)), metrics())));
    try std.testing.expect(pos(0, 11).eql(h.cursor_char(root, range(pos(0, 2), pos(1, 0)), metrics())));
}

test "helix set_range" {
    const buffer = try layer_buffer();
    defer buffer.deinit();
    const h = helix.test_internal;
    const root = buffer.root;
    var cursel: Buffer.CurSel = .{};
    h.set_range(root, &cursel, range(pos(0, 4), pos(0, 4)), metrics());
    try expect_range(range(pos(0, 4), pos(0, 5)), cursel.selection.?);
    try std.testing.expect(pos(0, 4).eql(cursel.cursor));
    h.set_range(root, &cursel, range(pos(0, 2), pos(1, 0)), metrics());
    try std.testing.expect(pos(0, 11).eql(cursel.cursor));
    h.set_range(root, &cursel, range(pos(0, 5), pos(0, 2)), metrics());
    try std.testing.expect(pos(0, 2).eql(cursel.cursor));
}

test "helix put_cursor" {
    const buffer = try layer_buffer();
    defer buffer.deinit();
    const h = helix.test_internal;
    const root = buffer.root;
    const forward = range(pos(0, 2), pos(0, 5));
    const reversed = range(pos(0, 5), pos(0, 2));
    try expect_range(range(pos(0, 8), pos(0, 8)), h.put_cursor(root, forward, pos(0, 8), .move, metrics()));
    try expect_range(range(pos(0, 2), pos(0, 9)), h.put_cursor(root, forward, pos(0, 8), .extend, metrics()));
    try expect_range(range(pos(0, 2), pos(0, 4)), h.put_cursor(root, forward, pos(0, 3), .extend, metrics()));
    try expect_range(range(pos(0, 3), pos(0, 0)), h.put_cursor(root, forward, pos(0, 0), .extend, metrics()));
    try expect_range(range(pos(0, 4), pos(0, 8)), h.put_cursor(root, reversed, pos(0, 7), .extend, metrics()));
    try expect_range(range(pos(0, 5), pos(0, 1)), h.put_cursor(root, reversed, pos(0, 1), .extend, metrics()));
    try expect_range(range(pos(0, 2), pos(1, 0)), h.put_cursor(root, forward, pos(0, 11), .extend, metrics()));
}

test "helix range transforms" {
    const buffer = try layer_buffer();
    defer buffer.deinit();
    const h = helix.test_internal;
    const root = buffer.root;
    const forward = range(pos(0, 2), pos(0, 5));
    const reversed = range(pos(0, 5), pos(0, 2));
    try expect_range(range(pos(0, 4), pos(0, 4)), h.collapse(root, forward, metrics()));
    try expect_range(range(pos(0, 2), pos(0, 2)), h.collapse(root, reversed, metrics()));
    try expect_range(reversed, h.to_insert_before(forward));
    try expect_range(reversed, h.to_insert_before(reversed));
    try expect_range(range(pos(0, 2), pos(0, 6)), h.to_insert_after(root, reversed, metrics()));
    try expect_range(forward, h.from_insert(root, h.to_insert_after(root, forward, metrics()), .append, metrics()));
    try expect_range(reversed, h.from_insert(root, reversed, .insert, metrics()));
}
