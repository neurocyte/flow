const std = @import("std");
const builtin = @import("builtin");
const Buffer = @import("Buffer");

const ArrayList = std.ArrayList;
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

fn get_big_doc(eol_mode: *Buffer.EolMode) !*Buffer {
    const nl_lines = 10000;

    var doc: std.Io.Writer.Allocating = .init(a);
    defer doc.deinit();

    for (0..nl_lines) |line_num| {
        try doc.writer.print("this is line {d}\n", .{line_num});
    }

    const now = std.Io.Clock.real.now(std.testing.io);
    var buf = try Buffer.create(a, now);
    var sanitized: bool = false;
    buf.update(try buf.load_from_string(doc.written(), eol_mode, &sanitized), now);
    return buf;
}

test "buffer" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    const root = try buffer.load_from_string(doc, &eol_mode, &sanitized);

    try std.testing.expect(root.is_balanced());
    buffer.update(root, now);

    const result: []const u8 = buffer.store_to_string_cached(buffer.root, eol_mode);
    try std.testing.expectEqualDeep(result, doc);
    try std.testing.expectEqual(doc.len, result.len);
    try std.testing.expectEqual(doc.len, buffer.root.length());
}

fn get_line(buf: *const Buffer, line: usize) ![]const u8 {
    var result: std.Io.Writer.Allocating = .init(a);
    try buf.root.get_line(line, &result.writer, metrics());
    return result.toOwnedSlice();
}

test "walk_from_line" {
    var eol_mode: Buffer.EolMode = .lf;
    const buffer = try get_big_doc(&eol_mode);
    defer buffer.deinit();

    const lines = buffer.root.lines();
    try std.testing.expectEqual(lines, 10001);

    const line0 = try get_line(buffer, 0);
    defer a.free(line0);
    try std.testing.expect(std.mem.eql(u8, line0, "this is line 0"));

    const line1 = try get_line(buffer, 1);
    defer a.free(line1);
    try std.testing.expect(std.mem.eql(u8, line1, "this is line 1"));

    const line100 = try get_line(buffer, 100);
    defer a.free(line100);
    try std.testing.expect(std.mem.eql(u8, line100, "this is line 100"));

    const line9999 = try get_line(buffer, 9999);
    defer a.free(line9999);
    try std.testing.expectEqualDeep("this is line 9999", line9999);
}

test "line_len" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    try std.testing.expectEqual(try buffer.root.line_width(0, metrics()), 8);
    try std.testing.expectEqual(try buffer.root.line_width(1, metrics()), 5);
}

test "get_byte_pos" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    try std.testing.expectEqual(0, try buffer.root.get_byte_pos(.{ .row = 0, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(9, try buffer.root.get_byte_pos(.{ .row = 1, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(11, try buffer.root.get_byte_pos(.{ .row = 1, .col = 2 }, metrics(), eol_mode));
    try std.testing.expectEqual(33, try buffer.root.get_byte_pos(.{ .row = 4, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(66, try buffer.root.get_byte_pos(.{ .row = 8, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(97, try buffer.root.get_byte_pos(.{ .row = 11, .col = 2 }, metrics(), eol_mode));

    eol_mode = .crlf;
    try std.testing.expectEqual(0, try buffer.root.get_byte_pos(.{ .row = 0, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(10, try buffer.root.get_byte_pos(.{ .row = 1, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(12, try buffer.root.get_byte_pos(.{ .row = 1, .col = 2 }, metrics(), eol_mode));
    try std.testing.expectEqual(37, try buffer.root.get_byte_pos(.{ .row = 4, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(74, try buffer.root.get_byte_pos(.{ .row = 8, .col = 0 }, metrics(), eol_mode));
    try std.testing.expectEqual(108, try buffer.root.get_byte_pos(.{ .row = 11, .col = 2 }, metrics(), eol_mode));
}

test "delete_bytes" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    buffer.update(try buffer.root.delete_bytes(3, try buffer.root.line_width(3, metrics()) - 1, 1, buffer.allocator, metrics()), now);
    const line3 = try get_line(buffer, 3);
    defer a.free(line3);
    try std.testing.expect(std.mem.eql(u8, line3, "us"));

    buffer.update(try buffer.root.delete_bytes(3, 0, 7, buffer.allocator, metrics()), now);
    const line3_1 = try get_line(buffer, 3);
    defer a.free(line3_1);
    try std.testing.expect(std.mem.eql(u8, line3_1, "your"));

    try std.testing.expect(buffer.root.is_balanced());
    buffer.update(try buffer.root.rebalance(buffer.allocator, buffer.allocator), now);
    try std.testing.expect(buffer.root.is_balanced());

    buffer.update(try buffer.root.delete_bytes(0, try buffer.root.line_width(0, metrics()) - 1, 2, buffer.allocator, metrics()), now);
    const line0 = try get_line(buffer, 0);
    defer a.free(line0);
    try std.testing.expect(std.mem.eql(u8, line0, "All youropes"));
}

fn check_line(buffer: *const Buffer, line_no: usize, expect: []const u8) !void {
    const line = try get_line(buffer, line_no);
    defer a.free(line);
    try std.testing.expect(std.mem.eql(u8, line, expect));
}

test "delete_bytes2" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    buffer.update(try buffer.root.delete_bytes(2, try buffer.root.line_width(2, metrics()) - 3, 6, buffer.allocator, metrics()), now);

    try check_line(buffer, 2, "are belong!");
    try check_line(buffer, 3, "All your");
    try check_line(buffer, 4, "ropes");
}

test "delete_bytes: nothing at a line end" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    buffer.update(try buffer.root.delete_bytes(1, try buffer.root.line_width(1, metrics()), 0, buffer.allocator, metrics()), now);

    try check_line(buffer, 0, "All your");
    try check_line(buffer, 1, "ropes");
    try check_line(buffer, 2, "are belong to");
    try std.testing.expectEqual(4, buffer.root.lines());
}

test "delete_bytes_with_tab_issue83" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\\t
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    const len = blk: {
        const line2 = try get_line(buffer, 2);
        const line3 = try get_line(buffer, 3);
        const line4 = try get_line(buffer, 4);
        defer a.free(line2);
        defer a.free(line3);
        defer a.free(line4);
        break :blk line2.len + 1 +
            line3.len + 1 +
            line4.len + 1;
    };

    buffer.update(try buffer.root.delete_bytes(2, 0, len, buffer.allocator, metrics()), now);

    try check_line(buffer, 2, "ropes");
}

test "insert_chars" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\B
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    const line0 = try get_line(buffer, 0);
    defer a.free(line0);
    try std.testing.expect(std.mem.eql(u8, line0, "B"));

    _, _, var root = try buffer.root.insert_chars(0, 0, "1", buffer.allocator, metrics());
    buffer.update(root, now);

    const line1 = try get_line(buffer, 0);
    defer a.free(line1);
    try std.testing.expect(std.mem.eql(u8, line1, "1B"));

    _, _, root = try root.insert_chars(0, 1, "2", buffer.allocator, metrics());
    buffer.update(root, now);

    const line2 = try get_line(buffer, 0);
    defer a.free(line2);
    try std.testing.expect(std.mem.eql(u8, line2, "12B"));

    _, _, root = try root.insert_chars(0, 2, "3", buffer.allocator, metrics());
    buffer.update(root, now);

    const line3 = try get_line(buffer, 0);
    defer a.free(line3);
    try std.testing.expect(std.mem.eql(u8, line3, "123B"));

    _, _, root = try root.insert_chars(0, 3, "4", buffer.allocator, metrics());
    buffer.update(root, now);

    const line4 = try get_line(buffer, 0);
    defer a.free(line4);
    try std.testing.expect(std.mem.eql(u8, line4, "1234B"));

    _, _, root = try root.insert_chars(0, 4, "5", buffer.allocator, metrics());
    buffer.update(root, now);

    const line5 = try get_line(buffer, 0);
    defer a.free(line5);
    try std.testing.expect(std.mem.eql(u8, line5, "12345B"));

    _, _, root = try root.insert_chars(0, 5, "6", buffer.allocator, metrics());
    buffer.update(root, now);

    const line6 = try get_line(buffer, 0);
    defer a.free(line6);
    try std.testing.expect(std.mem.eql(u8, line6, "123456B"));

    _, _, root = try root.insert_chars(0, 6, "7", buffer.allocator, metrics());
    buffer.update(root, now);

    const line7 = try get_line(buffer, 0);
    defer a.free(line7);
    try std.testing.expect(std.mem.eql(u8, line7, "1234567B"));

    const line, const col, root = try buffer.root.insert_chars(0, 7, "8\n9", buffer.allocator, metrics());
    buffer.update(root, now);

    const line8 = try get_line(buffer, 0);
    defer a.free(line8);
    const line9 = try get_line(buffer, 1);
    defer a.free(line9);
    try std.testing.expect(std.mem.eql(u8, line8, "12345678"));
    try std.testing.expect(std.mem.eql(u8, line9, "9B"));
    try std.testing.expectEqual(line, 1);
    try std.testing.expectEqual(col, 1);
}

const EditSet = @import("EditSet");

fn load(buffer: *Buffer, text: []const u8) !Buffer.Root {
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    return buffer.load_from_string(text, &eol_mode, &sanitized);
}

fn expect_content(root: Buffer.Root, expected: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try root.store_node(&text.writer, .lf);
    try std.testing.expectEqualStrings(expected, text.written());
}

test "hash: a root and its text give the same hash" {
    for ([_][]const u8{ "", "one", "one\n", "one\ntwo\n\nfour", "tab\there\n", "one\r\ntwo\r\n" }) |text| {
        const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
        defer buffer.deinit();
        try std.testing.expectEqual(EditSet.hash(text), (try load(buffer, text)).hash());
    }
}

test "hash: long lines, many lines and a CR at the end of a line" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..3000) |i| try text.print(a, "line {d} with some text\n", .{i});
    try text.appendNTimes(a, 'x', 40_000);
    try text.appendSlice(a, "\nshort\n");
    try text.appendNTimes(a, 'y', 16 * 1024);
    try text.appendSlice(a, "\nlone cr\r\r\nmid\rdle\nlast");
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    const root = try load(buffer, text.items);
    var stored: std.Io.Writer.Allocating = .init(a);
    defer stored.deinit();
    try root.store_node(&stored.writer, .lf);
    try std.testing.expectEqual(EditSet.hash(stored.written()), root.hash());
}

test "hash: Buffer.content_hash equals the hash of the root in both line end modes" {
    const now = std.Io.Clock.real.now(std.testing.io);
    for ([_][]const u8{ "one\ntwo\n", "one\r\ntwo\r\n", "two cr\r\r\nmid\rdle\r\nlast", "cr\r\nat\r\r\r\nend" }) |text| {
        const buffer = try Buffer.create(a, now);
        defer buffer.deinit();
        try buffer.load_from_string_and_update("test", text, now);
        try std.testing.expectEqual(buffer.root.hash(), buffer.content_hash());
        _, _, const root = try buffer.root.insert_chars(0, 0, "x", buffer.allocator, metrics());
        buffer.update(root, now);
        try std.testing.expectEqual(root.hash(), buffer.content_hash());
        try std.testing.expectEqual(root.hash(), buffer.content_hash());
    }
}

test "load: a line end with more than one CR is one CRLF" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "one\r\r\ntwo\r\r\r\nmid\rdle\r\n", now);
    try std.testing.expectEqual(Buffer.EolMode.crlf, buffer.file_eol_mode);
    try expect_content(buffer.root, "one\ntwo\nmid\rdle\n");
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try buffer.root.store_node(&text.writer, .crlf);
    try std.testing.expectEqualStrings("one\r\ntwo\r\nmid\rdle\r\n", text.written());
}

fn expect_final_newline(input: []const u8, expected: ?[]const u8) !void {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", input, now);
    const root = try buffer.root.add_final_newline(buffer.allocator, metrics()) orelse {
        try std.testing.expectEqual(@as(?[]const u8, null), expected);
        return;
    };
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try root.store_node(&text.writer, buffer.file_eol_mode);
    try std.testing.expectEqualStrings(expected.?, text.written());
}

test "add_final_newline: adds one line end in both line end modes, not to an empty file" {
    try expect_final_newline("one\ntwo", "one\ntwo\n");
    try expect_final_newline("one\r\ntwo", "one\r\ntwo\r\n");
    try expect_final_newline("", null);
    try expect_final_newline("one\ntwo\n", null);
    try expect_final_newline("one\r\ntwo\r\n", null);
}

test "update_longest_line_length: incremental result equals a full scan" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const pieces = [_][]const u8{ "a", "bb", "\n", "\n", "a long piece of text ", "x\ny\nz\n", "\t", "end" };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..200) |i| try text.print(a, "line {d}\n", .{i});
    try buffer.load_from_string_and_update("test", text.items, now);
    try buffer.update_longest_line_length(metrics());

    for (0..600) |_| {
        var root = buffer.root;
        // one to three changes before the next update, as with several cursors
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            const row = random.uintLessThan(usize, root.lines());
            const width = root.line_width(row, metrics()) catch 0;
            if (random.uintLessThan(u8, 3) == 0 and width > 0) {
                const col = random.uintLessThan(usize, width);
                const end_row = @min(root.lines() - 1, row + random.uintLessThan(usize, 3));
                const end_col = if (end_row == row) width else random.uintLessThan(usize, (root.line_width(end_row, metrics()) catch 0) + 1);
                root, _ = root.delete_range_char(.{ .begin = .{ .row = row, .col = col }, .end = .{ .row = end_row, .col = end_col } }, buffer.allocator, null, metrics()) catch continue;
            } else {
                _, _, root = root.insert_chars(row, random.uintLessThan(usize, width + 1), pieces[random.uintLessThan(usize, pieces.len)], buffer.allocator, metrics()) catch continue;
            }
        }
        buffer.update(root, now);
        try buffer.update_longest_line_length(metrics());
        var longest: usize = 0;
        for (0..root.lines()) |row| longest = @max(longest, root.line_width(row, metrics()) catch 0);
        try std.testing.expectEqual(longest, buffer.longest_line_len);
    }
}

test "shared text: the text outlives the cache entry that it came from" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "one\ntwo\n", now);

    const first = buffer.share_text(.lf);
    defer first.release();
    try std.testing.expectEqualStrings("one\ntwo\n", first.text);
    const again = buffer.share_text(.lf);
    defer again.release();
    try std.testing.expectEqual(first, again);

    _, _, const root = try buffer.root.insert_chars(0, 0, "x", buffer.allocator, metrics());
    buffer.update(root, now);
    const second = buffer.share_text(.lf);
    defer second.release();
    try std.testing.expectEqualStrings("xone\ntwo\n", second.text);
    try std.testing.expectEqualStrings("one\ntwo\n", first.text);
}

test "shared text: the diff base is the git content, or else the last saved content" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "saved\n", now);
    {
        const base = (try buffer.share_diff_base(.lf)).?;
        defer base.release();
        try std.testing.expectEqualStrings("saved\n", base.text);
    }
    try buffer.set_vcs_content("id1", "from ");
    {
        const base = (try buffer.share_diff_base(.lf)).?;
        defer base.release();
        try std.testing.expectEqualStrings("from ", base.text);
        try std.testing.expectEqualStrings("from ", buffer.get_vcs_content().?);
        // more content arrives while a holder still has the first part
        try buffer.set_vcs_content("id1", "git\n");
        try std.testing.expectEqualStrings("from ", base.text);
    }
    try std.testing.expectEqualStrings("from git\n", buffer.get_vcs_content().?);
    const base = (try buffer.share_diff_base(.lf)).?;
    defer base.release();
    try std.testing.expectEqualStrings("from git\n", base.text);
    const same = (try buffer.share_diff_base(.lf)).?;
    defer same.release();
    try std.testing.expectEqual(base, same);
}

test "hash: Buffer.content_hash follows the root" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try load(buffer, "one\n"), now);
    try std.testing.expectEqual(EditSet.hash("one\n"), buffer.content_hash());
    try std.testing.expectEqual(EditSet.hash("one\n"), buffer.content_hash());
    _, _, const root = try buffer.root.insert_chars(0, 3, "two", buffer.allocator, metrics());
    buffer.update(root, now);
    try std.testing.expectEqual(EditSet.hash("onetwo\n"), buffer.content_hash());
}

// the test metrics count a tab as one column, so these tests use no tabs
fn expect_apply_edit_set(src: []const u8, dst: []const u8) !void {
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    var edit_set: std.Io.Writer.Allocating = .init(a);
    defer edit_set.deinit();
    try EditSet.diff_strings(a, &edit_set, src, dst);
    const root = try load(buffer, src);
    const result = try root.apply_edit_set(buffer.allocator, a, .{ .bytes = edit_set.written() }, metrics());
    try expect_content(result, dst);
    try std.testing.expectEqual(EditSet.hash(dst), result.hash());
}

test "apply_edit_set: fixed cases" {
    try expect_apply_edit_set("", "new\n");
    try expect_apply_edit_set("old\n", "");
    try expect_apply_edit_set("one\ntwo\nthree\n", "one\nthree\n");
    try expect_apply_edit_set("one\ntwo\n", "zero\none\n2\nthree");
}

test "apply_edit_set: a wrong base hash changes nothing" {
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    var edit_set: std.Io.Writer.Allocating = .init(a);
    defer edit_set.deinit();
    try EditSet.diff_strings(a, &edit_set, "one\ntwo\n", "one\n2\n");
    const root = try load(buffer, "one\nTWO\n");
    try std.testing.expectError(error.BaseMismatch, root.apply_edit_set(buffer.allocator, a, .{ .bytes = edit_set.written() }, metrics()));
}

test "apply_edit_set: a wrong result hash is an error" {
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    var edit_set: std.Io.Writer.Allocating = .init(a);
    defer edit_set.deinit();
    try EditSet.write(&edit_set.writer, &.{.{ .begin = .{}, .end = .{}, .text = "x" }}, .{ .result_hash = EditSet.hash("other") });
    const root = try load(buffer, "one\n");
    try std.testing.expectError(error.ResultMismatch, root.apply_edit_set(buffer.allocator, a, .{ .bytes = edit_set.written() }, metrics()));
}

test "apply_edit_set: random strings round trip on a rope" {
    const pieces = [_][]const u8{ "a", "b", "c", " ", "\n", "\n", "fn ", "end", "x = 1;" };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    var dst: std.ArrayList(u8) = .empty;
    defer dst.deinit(a);

    for (0..300) |_| {
        src.clearRetainingCapacity();
        dst.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 40)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            switch (random.uintLessThan(u8, 10)) {
                0 => try src.appendSlice(a, piece),
                1 => try dst.appendSlice(a, piece),
                2 => {
                    try src.appendSlice(a, piece);
                    try dst.appendSlice(a, pieces[random.uintLessThan(usize, pieces.len)]);
                },
                else => {
                    try src.appendSlice(a, piece);
                    try dst.appendSlice(a, piece);
                },
            }
        }
        try expect_apply_edit_set(src.items, dst.items);
    }
}

fn expect_diff_roots(src_root: Buffer.Root, dst_root: Buffer.Root, src: []const u8, dst: []const u8) !usize {
    var edit_set: std.Io.Writer.Allocating = .init(a);
    defer edit_set.deinit();
    var byte_ranges: std.ArrayList(EditSet.ByteRange) = .empty;
    defer byte_ranges.deinit(a);
    try EditSet.diff_roots(a, &edit_set, src_root, dst_root, .{ .base_hash = EditSet.hash(src), .result_hash = EditSet.hash(dst) }, std.math.maxInt(usize), &byte_ranges);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, src);
    try EditSet.apply_to_string(a, &text, .{ .bytes = edit_set.written() });
    try std.testing.expectEqualStrings(dst, text.items);

    const edits = try EditSet.collect(a, .{ .bytes = edit_set.written() });
    defer a.free(edits);
    try std.testing.expectEqual(edits.len, byte_ranges.items.len);
    text.clearRetainingCapacity();
    try text.appendSlice(a, src);
    var index = edits.len;
    while (index > 0) {
        index -= 1;
        const range = byte_ranges.items[index];
        try text.replaceRange(a, range.begin, range.end - range.begin, edits[index].text);
    }
    try std.testing.expectEqualStrings(dst, text.items);
    return edits.len;
}

test "diff_roots: equal roots give no edits" {
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    const root = try load(buffer, "one\ntwo\n");
    try std.testing.expectEqual(0, try expect_diff_roots(root, root, "one\ntwo\n", "one\ntwo\n"));
}

test "diff_roots: roots that share nodes" {
    const buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer buffer.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..500) |i| try text.print(a, "line number {d}\n", .{i});
    const src_root = try load(buffer, text.items);

    _, _, const one_insert = try src_root.insert_chars(250, 4, "XYZ", buffer.allocator, metrics());
    var dst: std.Io.Writer.Allocating = .init(a);
    defer dst.deinit();
    try one_insert.store_node(&dst.writer, .lf);
    try std.testing.expectEqual(1, try expect_diff_roots(src_root, one_insert, text.items, dst.written()));

    // with a limit of a few lines the diff only works if the shared nodes are skipped
    var small: std.Io.Writer.Allocating = .init(a);
    defer small.deinit();
    try EditSet.diff_roots(a, &small, src_root, one_insert, .{}, 8, null);
    try EditSet.diff_roots(a, &small, one_insert, src_root, .{}, 8, null);
    const other_buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
    defer other_buffer.deinit();
    try std.testing.expectError(error.InputTooLarge, EditSet.diff_roots(a, &small, src_root, try load(other_buffer, "other\n"), .{}, 8, null));

    _, _, var two_edits = try one_insert.insert_chars(10, 0, "new line\n", buffer.allocator, metrics());
    two_edits = try two_edits.delete_bytes(480, 0, 12, buffer.allocator, metrics());
    dst.clearRetainingCapacity();
    try two_edits.store_node(&dst.writer, .lf);
    try std.testing.expectEqual(3, try expect_diff_roots(src_root, two_edits, text.items, dst.written()));

    _, _, const at_end = try src_root.insert_chars(500, 0, "tail", buffer.allocator, metrics());
    dst.clearRetainingCapacity();
    try at_end.store_node(&dst.writer, .lf);
    try std.testing.expectEqual(1, try expect_diff_roots(src_root, at_end, text.items, dst.written()));

    _, _, const at_begin = try src_root.insert_chars(0, 0, "head\n", buffer.allocator, metrics());
    dst.clearRetainingCapacity();
    try at_begin.store_node(&dst.writer, .lf);
    try std.testing.expectEqual(1, try expect_diff_roots(src_root, at_begin, text.items, dst.written()));
}

test "diff_roots: random texts, with shared nodes and without" {
    const pieces = [_][]const u8{ "a", "b", "c", " ", "\n", "\n", "fn ", "end", "x = 1;", "\u{e9}" };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    var dst: std.ArrayList(u8) = .empty;
    defer dst.deinit(a);

    for (0..300) |_| {
        src.clearRetainingCapacity();
        dst.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 60)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            switch (random.uintLessThan(u8, 12)) {
                0 => try src.appendSlice(a, piece),
                1 => try dst.appendSlice(a, piece),
                2 => {
                    try src.appendSlice(a, piece);
                    try dst.appendSlice(a, pieces[random.uintLessThan(usize, pieces.len)]);
                },
                else => {
                    try src.appendSlice(a, piece);
                    try dst.appendSlice(a, piece);
                },
            }
        }
        const src_buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
        defer src_buffer.deinit();
        const dst_buffer = try Buffer.create(a, std.Io.Clock.real.now(std.testing.io));
        defer dst_buffer.deinit();
        const src_root = try load(src_buffer, src.items);
        _ = try expect_diff_roots(src_root, try load(dst_buffer, dst.items), src.items, dst.items);

        var edit_set: std.Io.Writer.Allocating = .init(a);
        defer edit_set.deinit();
        try EditSet.diff_strings(a, &edit_set, src.items, dst.items);
        const shared = try src_root.apply_edit_set(src_buffer.allocator, a, .{ .bytes = edit_set.written() }, metrics());
        _ = try expect_diff_roots(src_root, shared, src.items, dst.items);
        _ = try expect_diff_roots(shared, src_root, dst.items, src.items);
    }
}

test "get_from_pos" {
    const now = std.Io.Clock.real.now(std.testing.io);
    var eol_mode: Buffer.EolMode = .lf;
    const buffer = try get_big_doc(&eol_mode);
    defer buffer.deinit();

    const lines = buffer.root.lines();
    try std.testing.expectEqual(lines, 10001);

    const line0 = try get_line(buffer, 0);
    defer a.free(line0);
    const line1 = try get_line(buffer, 1);
    defer a.free(line1);

    var result_buf: [1024]u8 = undefined;
    const result1 = buffer.root.get_from_pos(.{ .row = 0, .col = 0 }, &result_buf, metrics());
    try std.testing.expectEqualDeep(result1[0..line0.len], line0);

    const result2 = buffer.root.get_from_pos(.{ .row = 1, .col = 5 }, &result_buf, metrics());
    try std.testing.expectEqualDeep(result2[0 .. line1.len - 5], line1[5..]);

    _, _, const root = try buffer.root.insert_chars(1, 3, " ", buffer.allocator, metrics());
    buffer.update(root, now);

    const result3 = buffer.root.get_from_pos(.{ .row = 1, .col = 5 }, &result_buf, metrics());
    try std.testing.expectEqualDeep(result3[0 .. line1.len - 4], line1[4..]);
}

test "byte_offset_to_line_and_col" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    try std.testing.expectEqual(Buffer.Cursor{ .row = 0, .col = 0 }, buffer.root.byte_offset_to_line_and_col(0, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 0, .col = 8 }, buffer.root.byte_offset_to_line_and_col(8, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 1, .col = 0 }, buffer.root.byte_offset_to_line_and_col(9, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 1, .col = 2 }, buffer.root.byte_offset_to_line_and_col(11, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 4, .col = 0 }, buffer.root.byte_offset_to_line_and_col(33, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 8, .col = 0 }, buffer.root.byte_offset_to_line_and_col(66, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 11, .col = 2 }, buffer.root.byte_offset_to_line_and_col(97, metrics(), eol_mode));

    eol_mode = .crlf;

    try std.testing.expectEqual(Buffer.Cursor{ .row = 0, .col = 0 }, buffer.root.byte_offset_to_line_and_col(0, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 0, .col = 8 }, buffer.root.byte_offset_to_line_and_col(8, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 0, .col = 8 }, buffer.root.byte_offset_to_line_and_col(9, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 1, .col = 0 }, buffer.root.byte_offset_to_line_and_col(10, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 1, .col = 2 }, buffer.root.byte_offset_to_line_and_col(12, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 4, .col = 0 }, buffer.root.byte_offset_to_line_and_col(37, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 8, .col = 0 }, buffer.root.byte_offset_to_line_and_col(74, metrics(), eol_mode));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 11, .col = 2 }, buffer.root.byte_offset_to_line_and_col(108, metrics(), eol_mode));
}

fn test_reflow(input: []const u8, width: usize, expected: []const u8) !void {
    const out = try Buffer.reflow(a, input, width, .unicode, .spaces, metrics());
    defer a.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

fn test_reflow_tabs(input: []const u8, width: usize, expected: []const u8) !void {
    const out = try Buffer.reflow(a, input, width, .unicode, .tabs, metrics());
    defer a.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

test "reflow: prefix never contains alphas" {
    try test_reflow(
        "This is text\nThat is text\n",
        40,
        "This is text That is text\n",
    );
}

test "reflow: single paragraph detects non-alphanumeric prefix" {
    try test_reflow(
        "// this is a long comment that should wrap somewhere\n",
        30,
        "// this is a long comment\n// that should wrap somewhere\n",
    );
    try test_reflow(
        "    indented paragraph that wraps here please thanks\n",
        30,
        "    indented paragraph that\n    wraps here please thanks\n",
    );
    try test_reflow(
        "   // this is a long comment that should wrap somewhere\n",
        30,
        "   // this is a long comment\n   // that should wrap\n   // somewhere\n",
    );
}

test "reflow: markdown bullet section re-wraps each bullet" {
    try test_reflow(
        "- a long first bullet that wraps\n- second bullet\n- third\n",
        20,
        "- a long first\n  bullet that wraps\n- second bullet\n- third\n",
    );
    try test_reflow(
        "  - first item that is rather long\n  - second\n",
        20,
        "  - first item that\n    is rather long\n  - second\n",
    );
    try test_reflow(
        "- one long single bullet that should wrap around\n",
        20,
        "- one long single\n  bullet that\n  should wrap\n  around\n",
    );
}

test "reflow: bullets accept -, * and + markers" {
    try test_reflow(
        "* a long first bullet that wraps\n* second bullet\n",
        20,
        "* a long first\n  bullet that wraps\n* second bullet\n",
    );
    try test_reflow(
        "+ a long first bullet that wraps\n+ second bullet\n",
        20,
        "+ a long first\n  bullet that wraps\n+ second bullet\n",
    );
}

test "reflow: github task list bullets" {
    try test_reflow(
        "- [ ] a long first task item that wraps\n- [x] done item\n",
        25,
        "- [ ] a long first task\n      item that wraps\n- [x] done item\n",
    );
}

test "reflow: multi-byte unicode bullets align by column" {
    try test_reflow(
        "• a long first bullet that wraps\n• second\n",
        20,
        "• a long first\n  bullet that wraps\n• second\n",
    );
}

test "reflow: wraps on display width, not byte length" {
    try test_reflow(
        "日本 日本 日本\n",
        10,
        "日本 日本\n日本\n",
    );
}

test "reflow: tab indentation counts as tab_width columns" {
    try test_reflow_tabs(
        "\tword1 word2 word3\n",
        20,
        "\tword1 word2\n\tword3\n",
    );
}

test "reflow: indentation is regenerated in the document indent style" {
    try test_reflow(
        "\tword1 word2 word3\n",
        20,
        "        word1 word2\n        word3\n",
    );
    try test_reflow_tabs(
        "          word1 word2 word3\n",
        40,
        "\t  word1 word2 word3\n",
    );
}

test "reflow: bullet continuation keeps prefix tabs and pads with spaces" {
    try test_reflow_tabs(
        "\t- one two three four\n",
        24,
        "\t- one two three\n\t  four\n",
    );
}

fn test_nudge_delete(cursor_: Buffer.Cursor, nudge: Buffer.Selection, expected: ?Buffer.Cursor) !void {
    var cursor = cursor_;
    const survived = cursor.nudge_delete(.{ .sel = nudge });
    if (expected) |expected_| {
        try std.testing.expect(survived);
        try std.testing.expectEqual(expected_.row, cursor.row);
        try std.testing.expectEqual(expected_.col, cursor.col);
    } else try std.testing.expect(!survived);
}

test "nudge_delete: cursor before the deleted range is unchanged" {
    try test_nudge_delete(
        .{ .row = 2, .col = 3 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        .{ .row = 2, .col = 3 },
    );
}

test "nudge_delete: cursor inside the deleted range is removed" {
    try test_nudge_delete(
        .{ .row = 4, .col = 1 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        null,
    );
}

test "nudge_delete: single line delete shifts cursor left" {
    try test_nudge_delete(
        .{ .row = 3, .col = 10 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } },
        .{ .row = 3, .col = 8 },
    );
}

test "nudge_delete: multi line delete shifts cursor on a later row up" {
    try test_nudge_delete(
        .{ .row = 7, .col = 10 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        .{ .row = 5, .col = 10 },
    );
}

test "nudge_delete: multi line delete joins cursor on the last deleted row" {
    try test_nudge_delete(
        .{ .row = 5, .col = 10 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        .{ .row = 3, .col = 8 },
    );
}

test "nudge_delete: multi line delete with cursor at the range end" {
    try test_nudge_delete(
        .{ .row = 5, .col = 6 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        .{ .row = 3, .col = 4 },
    );
}

test "nudge_delete: cursor at the range begin survives" {
    try test_nudge_delete(
        .{ .row = 3, .col = 4 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } },
        .{ .row = 3, .col = 4 },
    );
    try test_nudge_delete(
        .{ .row = 3, .col = 4 },
        .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } },
        .{ .row = 3, .col = 4 },
    );
}

test "nudge_delete: selection ending at the range begin survives" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 1 }, .end = .{ .row = 3, .col = 4 } };
    try std.testing.expect(sel.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } }));
    try std.testing.expectEqual(1, sel.begin.col);
    try std.testing.expectEqual(4, sel.end.col);
}

test "nudge_delete: selection equal to the range is removed" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } };
    try std.testing.expect(!sel.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } }));
}

test "nudge_delete: selection extending beyond the range is shrunk" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 9 } };
    try std.testing.expect(sel.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } }));
    try std.testing.expectEqual(4, sel.begin.col);
    try std.testing.expectEqual(7, sel.end.col);
}

test "nudge_delete: selection overlapping the range begin is removed" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 1 }, .end = .{ .row = 3, .col = 5 } };
    try std.testing.expect(!sel.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } }));
}

test "nudge_delete: selection beginning at the range end survives" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 6 }, .end = .{ .row = 3, .col = 9 } };
    try std.testing.expect(sel.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } }));
    try std.testing.expectEqual(4, sel.begin.col);
    try std.testing.expectEqual(7, sel.end.col);
}

test "nudge_insert: cursor on a later row keeps its target column" {
    var cursor: Buffer.Cursor = .{ .row = 7, .col = 10, .target = 20 };
    cursor.nudge_insert(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } } });
    try std.testing.expectEqual(Buffer.Cursor{ .row = 9, .col = 10, .target = 20 }, cursor);
}

test "nudge_delete: cursor on a later row keeps its target column" {
    var cursor: Buffer.Cursor = .{ .row = 7, .col = 10, .target = 20 };
    try std.testing.expect(cursor.nudge_delete(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 5, .col = 6 } } }));
    try std.testing.expectEqual(Buffer.Cursor{ .row = 5, .col = 10, .target = 20 }, cursor);
}

fn tab_metrics() Buffer.Metrics {
    var metrics_ = metrics();
    metrics_.egc_length = struct {
        fn f(self: Buffer.Metrics, egcs: []const u8, colcount: *usize, abs_col: usize) usize {
            colcount.* = if (egcs[0] == '\t') self.tab_width - (abs_col % self.tab_width) else 1;
            return 1;
        }
    }.f;
    metrics_.egc_chunk_width = struct {
        fn f(self: Buffer.Metrics, chunk_: []const u8, abs_col_: usize) usize {
            var abs_col = abs_col_;
            for (chunk_) |c| abs_col += if (c == '\t') self.tab_width - (abs_col % self.tab_width) else 1;
            return abs_col - abs_col_;
        }
    }.f;
    return metrics_;
}

fn test_nudge_delete_doc(doc: []const u8, sel: Buffer.Selection, cursor_: Buffer.Cursor) !void {
    const now = std.Io.Clock.real.now(std.testing.io);
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    const pos = try buffer.root.get_byte_pos(cursor_, tab_metrics(), eol_mode);
    var size: usize = 0;
    const root, _ = try buffer.root.delete_range_char(sel, buffer.allocator, &size, tab_metrics());
    const expected = root.byte_offset_to_line_and_col(pos - size, tab_metrics(), eol_mode);

    var cursor = cursor_;
    try std.testing.expect(cursor.nudge_delete(.delete(sel, buffer.root, root, tab_metrics())));
    try std.testing.expectEqual(expected.row, cursor.row);
    try std.testing.expectEqual(expected.col, cursor.col);
}

fn test_nudge_insert_doc(doc: []const u8, at: Buffer.Cursor, text: []const u8, cursor_: Buffer.Cursor) !void {
    const now = std.Io.Clock.real.now(std.testing.io);
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);

    const pos = try buffer.root.get_byte_pos(cursor_, tab_metrics(), eol_mode);
    const row, const col, const root = try buffer.root.insert_chars(at.row, at.col, text, buffer.allocator, tab_metrics());
    const expected = root.byte_offset_to_line_and_col(pos + text.len, tab_metrics(), eol_mode);

    var cursor = cursor_;
    cursor.nudge_insert(.insert(.{ .begin = at, .end = .{ .row = row, .col = col } }, buffer.root, root, tab_metrics()));
    try std.testing.expectEqual(expected.row, cursor.row);
    try std.testing.expectEqual(expected.col, cursor.col);
}

test "nudge_delete: cursor follows its character" {
    try test_nudge_delete_doc(
        "ab ab Q\n",
        .{ .begin = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 2 } },
        .{ .row = 0, .col = 6 },
    );
    try test_nudge_delete_doc(
        "abcd\nef Q\n",
        .{ .begin = .{ .row = 0, .col = 4 }, .end = .{ .row = 1, .col = 2 } },
        .{ .row = 1, .col = 3 },
    );
}

test "nudge_delete: cursor follows its character across a tab" {
    try test_nudge_delete_doc(
        "ab\tab\tQ\n",
        .{ .begin = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 2 } },
        .{ .row = 0, .col = 16 },
    );
}

test "nudge_delete: cursor follows its character across a tab on a joined row" {
    try test_nudge_delete_doc(
        "abcd\nef\tQ\n",
        .{ .begin = .{ .row = 0, .col = 4 }, .end = .{ .row = 1, .col = 2 } },
        .{ .row = 1, .col = 8 },
    );
}

test "nudge_insert: cursor follows its character" {
    try test_nudge_insert_doc(" Q\n", .{ .row = 0, .col = 0 }, "ab", .{ .row = 0, .col = 1 });
    try test_nudge_insert_doc(" Q\n", .{ .row = 0, .col = 0 }, "ab\ncd", .{ .row = 0, .col = 1 });
}

test "nudge_insert: cursor follows its character across a tab" {
    try test_nudge_insert_doc("\tQ\n", .{ .row = 0, .col = 0 }, "ab", .{ .row = 0, .col = 8 });
}

test "nudge_insert: cursor before a tab follows its character" {
    try test_nudge_insert_doc("xyQ\tz\n", .{ .row = 0, .col = 0 }, "ab", .{ .row = 0, .col = 2 });
    try test_nudge_insert_doc("x\tyQ\n", .{ .row = 0, .col = 0 }, "ab\tcd\n\t", .{ .row = 0, .col = 9 });
}

test "nudge_insert: selection ending at the insert position does not grow" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 1 }, .end = .{ .row = 3, .col = 4 } };
    sel.nudge_insert(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } });
    try std.testing.expectEqual(1, sel.begin.col);
    try std.testing.expectEqual(4, sel.end.col);

    var reversed: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 1 } };
    reversed.nudge_insert(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } });
    try std.testing.expectEqual(4, reversed.begin.col);
    try std.testing.expectEqual(1, reversed.end.col);
}

test "nudge_insert: selection beginning at the insert position moves" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 8 } };
    sel.nudge_insert(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } });
    try std.testing.expectEqual(6, sel.begin.col);
    try std.testing.expectEqual(10, sel.end.col);
}

test "nudge_insert: empty selection at the insert position moves" {
    var sel: Buffer.Selection = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 4 } };
    sel.nudge_insert(.{ .sel = .{ .begin = .{ .row = 3, .col = 4 }, .end = .{ .row = 3, .col = 6 } } });
    try std.testing.expectEqual(6, sel.begin.col);
    try std.testing.expectEqual(6, sel.end.col);
}

test "nudge: replacing a selection keeps a cursor at its begin and moves a cursor at its end" {
    // replace (0,1)-(0,5) with one character: insert at the selection end, then delete the selection
    const insert: Buffer.Nudge = .{ .sel = .{ .begin = .{ .row = 0, .col = 5 }, .end = .{ .row = 0, .col = 6 } } };
    const delete: Buffer.Nudge = .{ .sel = .{ .begin = .{ .row = 0, .col = 1 }, .end = .{ .row = 0, .col = 5 } } };

    var at_begin: Buffer.Cursor = .{ .row = 0, .col = 1 };
    at_begin.nudge_insert(insert);
    try std.testing.expect(at_begin.nudge_delete(delete));
    try std.testing.expectEqual(1, at_begin.col);

    var at_end: Buffer.Cursor = .{ .row = 0, .col = 5 };
    at_end.nudge_insert(insert);
    try std.testing.expect(at_end.nudge_delete(delete));
    try std.testing.expectEqual(2, at_end.col);
}

fn count_leaves(node: Buffer.Root) u32 {
    return switch (node.*) {
        .node => |*n| count_leaves(n.left) + count_leaves(n.right),
        .leaf => 1,
    };
}

test "weights: leaves counts the leaves of the tree" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const doc: []const u8 =
        \\All your
        \\ropes
        \\are belong to
        \\us!
    ;
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    var root = try buffer.load_from_string(doc, &eol_mode, &sanitized);
    try std.testing.expectEqual(count_leaves(root), root.weights_sum().leaves);

    _, _, root = try root.insert_chars(1, 2, "one\ntwo\nthree", buffer.allocator, metrics());
    try std.testing.expectEqual(count_leaves(root), root.weights_sum().leaves);
    _, _, root = try root.insert_chars(0, 0, "x", buffer.allocator, metrics());
    try std.testing.expectEqual(count_leaves(root), root.weights_sum().leaves);

    root = try root.delete_range(.{ .begin = .{ .row = 1, .col = 1 }, .end = .{ .row = 3, .col = 2 } }, buffer.allocator, null, metrics());
    try std.testing.expectEqual(count_leaves(root), root.weights_sum().leaves);
    root = try root.delete_bytes(0, 0, 4, buffer.allocator, metrics());
    try std.testing.expectEqual(count_leaves(root), root.weights_sum().leaves);
}

fn expect_depth_bound(node: Buffer.Root) !void {
    switch (node.*) {
        .node => |*n| {
            try std.testing.expect(n.weights_sum.depth <= Buffer.max_depth(n.weights_sum.leaves));
            try expect_depth_bound(n.left);
            try expect_depth_bound(n.right);
        },
        .leaf => {},
    }
}

fn expect_text(root: Buffer.Root, expected: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try root.store_node(&text.writer, .lf);
    try std.testing.expectEqualStrings(expected, text.written());
}

test "rebuild: many lines inserted at one place in one call" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "first\nlast", now);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..100_000) |i| try text.print(a, "{d}\n", .{i});
    _, _, const root = try buffer.root.insert_chars(1, 0, text.items, buffer.allocator, metrics());

    try expect_depth_bound(root);
    try std.testing.expectEqual(100_002, root.lines());
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    try expected.print(a, "first\n{s}last", .{text.items});
    try expect_text(root, expected.items);
}

test "rebuild: lines appended at the end one at a time" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "", now);

    const n = 20_000;
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    var root = buffer.root;
    const stats_before = Buffer.rebuild_stats;
    for (0..n) |i| {
        var line_buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "line {d}\n", .{i});
        _, _, root = try root.insert_chars(root.lines() - 1, 0, line, buffer.allocator, metrics());
        try expected.appendSlice(a, line);
    }
    const rebuilt_leaves = Buffer.rebuild_stats.rebuilt_leaves - stats_before.rebuilt_leaves;

    try expect_depth_bound(root);
    try expect_text(root, expected.items);
    try std.testing.expect(rebuilt_leaves < 4 * n * @as(usize, std.math.log2_int_ceil(usize, n)));
}

test "rebuild: characters typed one at a time at one place" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    try buffer.load_from_string_and_update("test", "begin end", now);

    var root = buffer.root;
    for (0..10_000) |i| {
        _, _, root = try root.insert_chars(0, 6 + i, "x", buffer.allocator, metrics());
    }

    try expect_depth_bound(root);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    try expected.appendSlice(a, "begin ");
    try expected.appendNTimes(a, 'x', 10_000);
    try expected.appendSlice(a, "end");
    try expect_text(root, expected.items);
}

fn model_offset(text: []const u8, row: usize, col: usize) usize {
    var offset: usize = 0;
    for (0..row) |_| offset += (std.mem.indexOfScalar(u8, text[offset..], '\n') orelse unreachable) + 1;
    return offset + col;
}

test "rebuild: random inserts and deletes match a string model" {
    const now = std.Io.Clock.real.now(std.testing.io);
    const pieces = [_][]const u8{ "a", "bb", "\n", "\n\n", "some text ", "x\ny\nz\n", "end" };
    var prng: std.Random.DefaultPrng = .init(0x7ee5);
    const random = prng.random();
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(a);
    for (0..50) |i| try model.print(a, "line {d}\n", .{i});
    try buffer.load_from_string_and_update("test", model.items, now);

    var root = buffer.root;
    for (0..3000) |_| {
        const row = random.uintLessThan(usize, root.lines());
        const width = try root.line_width(row, metrics());
        if (random.uintLessThan(u8, 3) == 0) {
            const end_row = @min(root.lines() - 1, row + random.uintLessThan(usize, 3));
            const col = random.uintLessThan(usize, width + 1);
            const end_width = try root.line_width(end_row, metrics());
            const end_col = if (end_row == row) col + random.uintLessThan(usize, width - col + 1) else random.uintLessThan(usize, end_width + 1);
            const begin = model_offset(model.items, row, col);
            const end = model_offset(model.items, end_row, end_col);
            if (begin == end) continue;
            root = try root.delete_range(.{ .begin = .{ .row = row, .col = col }, .end = .{ .row = end_row, .col = end_col } }, buffer.allocator, null, metrics());
            try model.replaceRange(a, begin, end - begin, "");
        } else {
            const col = random.uintLessThan(usize, width + 1);
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            _, _, root = try root.insert_chars(row, col, piece, buffer.allocator, metrics());
            try model.insertSlice(a, model_offset(model.items, row, col), piece);
        }
        try expect_depth_bound(root);
    }
    try expect_text(root, model.items);
}

fn detected_indent_size(doc: []const u8) !?usize {
    const now = std.Io.Clock.real.now(std.testing.io);
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string(doc, &eol_mode, &sanitized), now);
    return buffer.detected_indent_size;
}

test "detected_indent_size" {
    try std.testing.expectEqual(null, try detected_indent_size("a\nb\n"));
    try std.testing.expectEqual(null, try detected_indent_size("a\n\tb\n"));
    try std.testing.expectEqual(null, try detected_indent_size("a\n b\n c\n"));
    try std.testing.expectEqual(2, try detected_indent_size("a\n b\n  c\n"));
    try std.testing.expectEqual(4, try detected_indent_size("a\n    b\n        c\n    d\n"));
    // block comment continuation lines do not win over the real indent
    try std.testing.expectEqual(4, try detected_indent_size("/*\n * a\n * b\n * c\n */\nf {\n    x\n    y\n}\n"));
    // an odd alignment level does not pull the result down to 1
    try std.testing.expectEqual(2, try detected_indent_size("a\n  b\n  c\n  d\n    e\n    f\n   g\n"));
}

test "redetect_indent_size" {
    const now = std.Io.Clock.real.now(std.testing.io);
    var eol_mode: Buffer.EolMode = .lf;
    var sanitized: bool = false;
    const buffer = try Buffer.create(a, now);
    defer buffer.deinit();
    buffer.update(try buffer.load_from_string("a\n b\n", &eol_mode, &sanitized), now);
    try std.testing.expectEqual(null, buffer.detected_indent_size);
    buffer.update(try buffer.load_from_string("a\n  b\n    c\n", &eol_mode, &sanitized), now);
    buffer.detected_indent_size = null;
    buffer.redetect_indent_size();
    try std.testing.expectEqual(2, buffer.detected_indent_size);
}
