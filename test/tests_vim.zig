const std = @import("std");
const Buffer = @import("Buffer");
const Cursor = @import("Buffer").Cursor;

const vim = @import("tui").exports.mode.vim.test_internal;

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

test "j and k keep the target column across a short line" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string("abcdef\nxy\nabcdef\n", &eol_mode, &sanitized), now);

    var cursor: Cursor = .{ .row = 0, .col = 4, .target = 4 };
    try vim.down(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(1, cursor.col);
    try vim.down(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(4, cursor.col);

    try vim.up(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(1, cursor.col);
    try vim.up(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(4, cursor.col);
}

test "j and k after $ keep to the end of the line across a short line" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string("abcdef\nxy\nabcdefgh\n", &eol_mode, &sanitized), now);

    var cursor: Cursor = .{ .row = 0, .col = 0 };
    try vim.end(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(5, cursor.col);
    try vim.down(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(1, cursor.col);
    try vim.down(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(7, cursor.col);

    try vim.up(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(1, cursor.col);
    try vim.up(buffer.root, &cursor, metrics());
    try std.testing.expectEqual(5, cursor.col);
}
