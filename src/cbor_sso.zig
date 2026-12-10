const std = @import("std");
const cbor = @import("cbor");

const TaggedSlice = union(enum) { none, slice: []const u8 };

pub const SmallRaw = union(enum) {
    local: [max_local_len]u8,
    arena: []const u8,
    pub const empty: @This() = .{ .arena = &.{} };
    pub const max_local_len = @sizeOf(TaggedSlice) - 1;

    pub fn raw(self: *const @This()) cbor.Raw {
        return .{ .bytes = switch (self.*) {
            .local => |*bytes| bytes,
            .arena => |bytes| bytes,
        } };
    }

    pub fn is_empty(self: *const @This()) bool {
        return switch (self.*) {
            .local => false,
            .arena => |bytes| bytes.len == 0,
        };
    }

    pub fn init_fixed(value: anytype) error{NoSpaceLeft}!@This() {
        var bytes: [max_local_len]u8 = @splat(0);
        var writer: std.Io.Writer = .fixed(&bytes);
        cbor.writeValue(&writer, value) catch return error.NoSpaceLeft;
        return .{ .local = bytes };
    }

    pub fn init(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}!@This() {
        return init_fixed(value) catch {
            var writer: std.Io.Writer.Allocating = .init(arena);
            errdefer writer.deinit();
            cbor.writeValue(&writer.writer, value) catch return error.OutOfMemory;
            return .{ .arena = try writer.toOwnedSlice() };
        };
    }

    pub fn from_raw_fixed(value: cbor.Raw) error{NoSpaceLeft}!@This() {
        if (value.bytes.len == 0) return empty;
        if (value.bytes.len > max_local_len) return error.NoSpaceLeft;
        var bytes: [max_local_len]u8 = @splat(0);
        @memcpy(bytes[0..value.bytes.len], value.bytes);
        return .{ .local = bytes };
    }

    pub fn from_raw(arena: std.mem.Allocator, value: cbor.Raw) error{OutOfMemory}!@This() {
        return from_raw_fixed(value) catch |e| switch (e) {
            error.NoSpaceLeft => .{ .arena = try arena.dupe(u8, value.bytes) },
        };
    }
};

const testing = std.testing;

fn expect_zero_padding(value: *const SmallRaw, used: usize) !void {
    const bytes = value.raw().bytes;
    try testing.expectEqual(SmallRaw.max_local_len, bytes.len);
    for (bytes[used..]) |b| try testing.expectEqual(0, b);
}

test "size of a tagged slice" {
    try testing.expectEqual(@sizeOf(TaggedSlice), @sizeOf(SmallRaw));
}

test "empty is the empty raw value" {
    try testing.expect(SmallRaw.empty.is_empty());
    try testing.expectEqual(0, SmallRaw.empty.raw().bytes.len);
    try testing.expect((try SmallRaw.from_raw_fixed(.empty)).is_empty());
    try testing.expect((try SmallRaw.from_raw(testing.allocator, .empty)).is_empty());
}

test "local values are never empty" {
    try testing.expect(!(try SmallRaw.init_fixed(null)).is_empty());
    try testing.expect(!(try SmallRaw.init_fixed(0)).is_empty());
    try testing.expect(!(try SmallRaw.init_fixed(.{})).is_empty());
    try testing.expect(!(try SmallRaw.from_raw_fixed(.{ .bytes = cbor.null_value })).is_empty());
}

test "arena values are not empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value: SmallRaw = try .init(arena.allocator(), .{ "vim", "visual_line_anchor", 1 });
    try testing.expect(value == .arena);
    try testing.expect(!value.is_empty());
}

test "small value stays local" {
    const value: SmallRaw = try .init_fixed(.{ "a", 12345 });
    try testing.expect(value == .local);
    var iter = value.raw().bytes;
    var col: usize = 0;
    try testing.expect(try cbor.matchValue(&iter, .{ "a", cbor.extract(&col) }));
    try testing.expectEqual(12345, col);
}

test "raw of a local value is the zero padded buffer" {
    const value: SmallRaw = try .init_fixed(.{ "a", 1 });
    var iter = value.raw().bytes;
    try testing.expect(try cbor.matchValue(&iter, .{ "a", 1 }));
    const used = SmallRaw.max_local_len - iter.len;
    try testing.expectEqual(4, used);
    try expect_zero_padding(&value, used);
    while (iter.len > 0) try testing.expect(try cbor.matchValue(&iter, 0));
}

test "from_raw_fixed pads a short value with zeros" {
    const encoded = [_]u8{ 0x82, 0x61, 'a', 0x01 };
    const value: SmallRaw = try .from_raw_fixed(.{ .bytes = &encoded });
    try testing.expectEqualSlices(u8, &encoded, value.raw().bytes[0..encoded.len]);
    try expect_zero_padding(&value, encoded.len);
    var iter = value.raw().bytes;
    try testing.expect(try cbor.matchValue(&iter, .{ "a", 1 }));
}

test "max_local_len bytes fit, one more does not" {
    const fits: [SmallRaw.max_local_len - 1]u8 = @splat('a');
    const too_long: [SmallRaw.max_local_len]u8 = @splat('a');
    const value: SmallRaw = try .init_fixed(@as([]const u8, &fits));
    try testing.expectEqual(SmallRaw.max_local_len, value.raw().bytes.len);
    var iter = value.raw().bytes;
    try testing.expect(try cbor.matchValue(&iter, @as([]const u8, &fits)));
    try testing.expectEqual(0, iter.len);
    try testing.expectError(error.NoSpaceLeft, SmallRaw.init_fixed(@as([]const u8, &too_long)));
}

test "init stores large values in the arena with their exact length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value: SmallRaw = try .init(arena.allocator(), .{ "vim", "visual_line_anchor", 12345 });
    try testing.expect(value == .arena);
    var iter = value.raw().bytes;
    try testing.expect(try cbor.matchValue(&iter, .{ "vim", "visual_line_anchor", 12345 }));
    try testing.expectEqual(0, iter.len);
    const small: SmallRaw = try .init(arena.allocator(), .{ "a", 1 });
    try testing.expect(small == .local);
}

test "from_raw keeps the bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const small: SmallRaw = try .init_fixed(.{ "a", 1 });
    const copy: SmallRaw = try .from_raw_fixed(small.raw());
    try testing.expect(copy == .local);
    try testing.expectEqualSlices(u8, small.raw().bytes, copy.raw().bytes);
    const large: SmallRaw = try .init(arena.allocator(), .{ "vim", "visual_line_anchor", 1 });
    try testing.expectError(error.NoSpaceLeft, SmallRaw.from_raw_fixed(large.raw()));
    const large_copy: SmallRaw = try .from_raw(arena.allocator(), large.raw());
    try testing.expect(large_copy == .arena);
    try testing.expect(large_copy.arena.ptr != large.arena.ptr);
    try testing.expectEqualSlices(u8, large.raw().bytes, large_copy.raw().bytes);
    const small_copy: SmallRaw = try .from_raw(arena.allocator(), small.raw());
    try testing.expect(small_copy == .local);
    try testing.expectEqualSlices(u8, small.raw().bytes, small_copy.raw().bytes);
}

test "copies of a local value are independent" {
    var value: SmallRaw = try .init_fixed(.{ "a", 1 });
    const copy = value;
    value = try .init_fixed(.{ "b", 2 });
    var iter = copy.raw().bytes;
    try testing.expect(try cbor.matchValue(&iter, .{ "a", 1 }));
}
