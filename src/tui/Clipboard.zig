const std = @import("std");
const cbor = @import("cbor");

allocator: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,
current_group_number: usize = 0,

pub const Entry = struct {
    text: []const u8 = &.{},
    group: usize = 0,
    meta: []const cbor.Raw = &.{},

    fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        free_meta(allocator, self.meta);
    }

    fn add_meta(self: *@This(), allocator: std.mem.Allocator, value: []const u8) error{OutOfMemory}!void {
        const bytes = try allocator.dupe(u8, value);
        errdefer allocator.free(bytes);
        const meta = try allocator.alloc(cbor.Raw, self.meta.len + 1);
        @memcpy(meta[0..self.meta.len], self.meta);
        meta[self.meta.len] = .{ .bytes = bytes };
        allocator.free(self.meta);
        self.meta = meta;
    }

    pub fn match_meta(self: @This(), pattern: anytype) bool {
        for (self.meta) |value|
            if (cbor.match(value.bytes, pattern) catch false) return true;
        return false;
    }
};

fn free_meta(allocator: std.mem.Allocator, meta: []const cbor.Raw) void {
    for (meta) |value| allocator.free(value.bytes);
    allocator.free(meta);
}

pub fn init(allocator: std.mem.Allocator) @This() {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *@This()) void {
    for (self.entries.items) |entry| entry.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.entries = .empty;
    self.current_group_number = 0;
}

pub fn clear_all(self: *@This()) void {
    self.deinit();
}

pub fn remove(self: *@This(), idx: usize) void {
    const removed = self.entries.orderedRemove(idx);
    removed.deinit(self.allocator);
}

pub fn get_history(self: *const @This()) []const Entry {
    return self.entries.items;
}

pub fn peek_chunk(self: *const @This()) ?[]const u8 {
    const clipboard = self.entries.items;
    return if (clipboard.len > 0) clipboard[clipboard.len - 1].text else null;
}

pub fn start_group(self: *@This()) void {
    self.current_group_number += 1;
}

pub fn current_group(self: *const @This()) usize {
    return self.current_group_number;
}

pub fn group_size(self: *const @This(), group: usize) usize {
    const clipboard = self.entries.items;
    if (clipboard.len == 0) return 0;
    var count: usize = 0;
    var idx: usize = clipboard.len - 1;
    while (clipboard[idx].group != group) {
        if (idx == 0) return 0 else idx -= 1;
    }
    while (clipboard[idx].group == group) {
        count += 1;
        if (idx == 0) break else idx -= 1;
    }
    return count;
}

pub fn get_group(self: *const @This(), group_idx: usize) []const Entry {
    const clipboard = self.entries.items;
    const group = self.current_group_number -| group_idx;
    if (clipboard.len == 0) return &.{};
    var group_end: usize = clipboard.len;
    while (clipboard[group_end - 1].group != group) {
        if (group_end == 1) return &.{} else group_end -= 1;
    }
    var group_begin: usize = group_end;
    while (clipboard[group_begin - 1].group == group) {
        group_begin -= 1;
        if (group_begin == 0) break;
    }
    return clipboard[group_begin..group_end];
}

pub fn add_chunk(self: *@This(), text: []const u8) void {
    self.add_chunk_meta(text, &.{});
}

pub fn add_chunk_meta(self: *@This(), text: []const u8, meta: []const cbor.Raw) void {
    const chunk = self.entries.addOne(self.allocator) catch @panic("OOM Clipboard.add_chunk");
    chunk.* = .{ .text = text, .group = self.current_group_number, .meta = meta };
}

pub fn group_add_meta(self: *@This(), group: usize, value: anytype) error{OutOfMemory}!void {
    var buffer: std.Io.Writer.Allocating = .init(self.allocator);
    defer buffer.deinit();
    cbor.writeValue(&buffer.writer, value) catch return error.OutOfMemory;
    for (self.entries.items) |*entry| if (entry.group == group)
        try entry.add_meta(self.allocator, buffer.written());
}

pub fn system_clipboard_text(self: *const @This(), allocator: std.mem.Allocator) error{ Stop, WriteFailed, OutOfMemory }![]const u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    const writer = &buffer.writer;
    const clipboard = self.get_group(0);
    var first = true;
    for (clipboard) |chunk| {
        if (first) first = false else try writer.writeByte('\n');
        try writer.writeAll(chunk.text);
    }
    return buffer.toOwnedSlice();
}

pub fn write_state(self: *const @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try cbor.writeArrayHeader(writer, self.entries.items.len);
    for (self.entries.items) |entry| {
        try cbor.writeArrayHeader(writer, 3);
        try cbor.writeValue(writer, entry.group);
        try cbor.writeValue(writer, entry.text);
        try cbor.writeValue(writer, entry.meta);
    }
}

pub fn extract_state(self: *@This(), iter: *[]const u8) !void {
    self.clear_all();
    var len = try cbor.decodeArrayHeader(iter);
    try self.entries.ensureUnusedCapacity(self.allocator, len);
    var prev_group: usize = 0;
    while (len > 0) : (len -= 1) {
        const len_ = try cbor.decodeArrayHeader(iter);
        if (len_ != 3) return error.MatchClipboardArrayFailed;
        var group: usize = 0;
        var text: []const u8 = undefined;
        if (!try cbor.matchValue(iter, cbor.extract(&group))) return error.MatchClipboardGroupFailed;
        if (!try cbor.matchValue(iter, cbor.extract(&text))) return error.MatchClipboardTextFailed;
        var meta: []cbor.Raw = &.{};
        if (!try cbor.matchValue(iter, cbor.extractAlloc(&meta, self.allocator))) return error.MatchClipboardMetaFailed;
        for (meta, 0..) |*value, i| value.bytes = self.allocator.dupe(u8, value.bytes) catch |e| {
            for (meta[i..]) |*rest| rest.bytes = &.{};
            free_meta(self.allocator, meta);
            return e;
        };
        errdefer free_meta(self.allocator, meta);
        if (prev_group != group) self.start_group();
        prev_group = group;
        self.add_chunk_meta(try self.allocator.dupe(u8, text), meta);
    }
}

const testing = std.testing;

fn test_add(clipboard: *@This(), text: []const u8) !void {
    clipboard.add_chunk(try clipboard.allocator.dupe(u8, text));
}

test "group_add_meta tags only the entries of the group" {
    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    clipboard.start_group();
    try test_add(&clipboard, "one");
    clipboard.start_group();
    try test_add(&clipboard, "two");
    try test_add(&clipboard, "three");
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });

    const history = clipboard.get_history();
    try testing.expect(!history[0].match_meta(.{ "vim", "linewise" }));
    try testing.expect(history[1].match_meta(.{ "vim", "linewise" }));
    try testing.expect(history[2].match_meta(.{ "vim", "linewise" }));
}

test "group_add_meta on an empty group does nothing" {
    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    clipboard.start_group();
    try test_add(&clipboard, "one");
    clipboard.start_group();
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });
    try testing.expectEqual(0, clipboard.get_history()[0].meta.len);
}

test "match_meta matches, extracts and rejects" {
    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    clipboard.start_group();
    try test_add(&clipboard, "one");
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "register", "a" });

    const entry = clipboard.get_history()[0];
    var register: []const u8 = undefined;
    try testing.expect(entry.match_meta(.{ "vim", "register", cbor.extract(&register) }));
    try testing.expectEqualStrings("a", register);
    try testing.expect(entry.match_meta(.{ "vim", "linewise" }));
    try testing.expect(!entry.match_meta(.{ "mimetype", cbor.any }));
    try testing.expect(!(@This().Entry{}).match_meta(.{ "vim", "linewise" }));
}

test "remove frees the meta of an entry" {
    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    clipboard.start_group();
    try test_add(&clipboard, "one");
    try test_add(&clipboard, "two");
    try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });
    clipboard.remove(0);
    try testing.expectEqual(1, clipboard.get_history().len);
    try testing.expectEqualStrings("two", clipboard.get_history()[0].text);
}

test "write_state and extract_state keep entries, groups and meta" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    {
        var clipboard: @This() = .init(testing.allocator);
        defer clipboard.deinit();
        clipboard.start_group();
        try test_add(&clipboard, "one");
        clipboard.start_group();
        try test_add(&clipboard, "two\n");
        try test_add(&clipboard, "three\n");
        try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });
        try clipboard.write_state(&buffer.writer);
    }

    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    clipboard.start_group();
    try test_add(&clipboard, "stale");
    var iter: []const u8 = buffer.written();
    try clipboard.extract_state(&iter);
    try testing.expectEqual(0, iter.len);

    const history = clipboard.get_history();
    try testing.expectEqual(3, history.len);
    try testing.expectEqualStrings("one", history[0].text);
    try testing.expectEqualStrings("two\n", history[1].text);
    try testing.expectEqualStrings("three\n", history[2].text);
    try testing.expectEqual(history[1].group, history[2].group);
    try testing.expect(history[0].group != history[1].group);
    try testing.expect(!history[0].match_meta(.{ "vim", "linewise" }));
    try testing.expect(history[1].match_meta(.{ "vim", "linewise" }));
    try testing.expect(history[2].match_meta(.{ "vim", "linewise" }));
    try testing.expectEqual(2, clipboard.get_group(0).len);
}

test "extract_state rejects entries without meta" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    const writer = &buffer.writer;
    try cbor.writeArrayHeader(writer, 1);
    try cbor.writeValue(writer, .{ 1, "one" });

    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    var iter: []const u8 = buffer.written();
    try testing.expectError(error.MatchClipboardArrayFailed, clipboard.extract_state(&iter));
}

test "extract_state frees a partly read entry" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    const writer = &buffer.writer;
    try cbor.writeArrayHeader(writer, 1);
    try cbor.writeArrayHeader(writer, 3);
    try cbor.writeValue(writer, 1);
    try cbor.writeValue(writer, "one");
    try cbor.writeArrayHeader(writer, 2);
    try cbor.writeValue(writer, .{ "vim", "linewise" });

    var clipboard: @This() = .init(testing.allocator);
    defer clipboard.deinit();
    var iter: []const u8 = buffer.written();
    try testing.expectError(error.TooShort, clipboard.extract_state(&iter));
}

fn test_extract_state(allocator: std.mem.Allocator, state: []const u8) !void {
    var clipboard: @This() = .init(allocator);
    defer clipboard.deinit();
    var iter = state;
    try clipboard.extract_state(&iter);
}

test "extract_state frees everything when an allocation fails" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    {
        var clipboard: @This() = .init(testing.allocator);
        defer clipboard.deinit();
        clipboard.start_group();
        try test_add(&clipboard, "one");
        try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "linewise" });
        try clipboard.group_add_meta(clipboard.current_group(), .{ "vim", "register", "a" });
        try clipboard.write_state(&buffer.writer);
    }
    try testing.checkAllAllocationFailures(testing.allocator, test_extract_state, .{buffer.written()});
}
