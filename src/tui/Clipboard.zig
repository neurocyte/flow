const std = @import("std");
const cbor = @import("cbor");

allocator: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,
current_group_number: usize = 0,

pub const Entry = struct {
    text: []const u8 = &.{},
    group: usize = 0,

    fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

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
    const chunk = self.entries.addOne(self.allocator) catch @panic("OOM Clipboard.add_chunk");
    chunk.text = text;
    chunk.group = self.current_group_number;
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
        try cbor.writeArrayHeader(writer, 2);
        try cbor.writeValue(writer, entry.group);
        try cbor.writeValue(writer, entry.text);
    }
}

pub fn extract_state(self: *@This(), iter: *[]const u8) !void {
    self.clear_all();
    var len = try cbor.decodeArrayHeader(iter);
    var prev_group: usize = 0;
    while (len > 0) : (len -= 1) {
        const len_ = try cbor.decodeArrayHeader(iter);
        if (len_ != 2) return error.MatchClipboardArrayFailed;
        var group: usize = 0;
        var text: []const u8 = undefined;
        if (!try cbor.matchValue(iter, cbor.extract(&group))) return error.MatchClipboardGroupFailed;
        if (!try cbor.matchValue(iter, cbor.extract(&text))) return error.MatchClipboardTextFailed;
        if (prev_group != group) self.start_group();
        prev_group = group;
        self.add_chunk(try self.allocator.dupe(u8, text));
    }
}
