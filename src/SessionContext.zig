const std = @import("std");

const SessionContext = @This();

allocator: std.mem.Allocator,
slots: std.ArrayList(?*anyopaque) = .empty,
creation_order: std.ArrayList(Entry) = .empty,

const Entry = struct {
    ptr: *anyopaque,
    destroy: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
};

threadlocal var current_: ?*SessionContext = null;

pub fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*SessionContext {
    const self = try allocator.create(SessionContext);
    self.* = .{ .allocator = allocator };
    return self;
}

pub fn destroy(self: *SessionContext) void {
    while (self.creation_order.pop()) |entry|
        entry.destroy(entry.ptr, self.allocator);
    self.creation_order.deinit(self.allocator);
    self.slots.deinit(self.allocator);
    if (current_ == self) current_ = null;
    self.allocator.destroy(self);
}

pub fn enter(ctx: ?*SessionContext) ?*SessionContext {
    const previous = current_;
    current_ = ctx;
    return previous;
}

pub fn current() *SessionContext {
    return current_ orelse @panic("session context call out of context");
}

pub fn get(comptime T: type) *T {
    return current().state(T);
}

pub fn is_current() bool {
    return current_ != null;
}

pub fn state(self: *SessionContext, comptime T: type) *T {
    const idx = slot_index(T);
    if (idx < self.slots.items.len) if (self.slots.items[idx]) |ptr|
        return @ptrCast(@alignCast(ptr));
    return self.create_state(T, idx) catch |e| std.debug.panic("SessionContext.state({s}): {t}", .{ @typeName(T), e });
}

fn create_state(self: *SessionContext, comptime T: type, idx: usize) error{OutOfMemory}!*T {
    if (idx >= self.slots.items.len)
        try self.slots.appendNTimes(self.allocator, null, idx + 1 - self.slots.items.len);
    try self.creation_order.ensureUnusedCapacity(self.allocator, 1);
    const ptr = try self.allocator.create(T);
    ptr.* = .{};
    self.slots.items[idx] = ptr;
    self.creation_order.appendAssumeCapacity(.{ .ptr = ptr, .destroy = Destroyer(T).destroy });
    return ptr;
}

fn Destroyer(comptime T: type) type {
    return struct {
        fn destroy(ptr: *anyopaque, allocator: std.mem.Allocator) void {
            const p: *T = @ptrCast(@alignCast(ptr));
            if (@hasDecl(T, "deinit")) p.deinit(allocator);
            allocator.destroy(p);
        }
    };
}

const unassigned = std.math.maxInt(usize);
var next_slot_index: std.atomic.Value(usize) = .init(0);

fn slot_index(comptime T: type) usize {
    const S = struct {
        comptime {
            _ = T;
        }
        var index: std.atomic.Value(usize) = .init(unassigned);
    };
    const idx = S.index.load(.acquire);
    if (idx != unassigned) return idx;
    const new = next_slot_index.fetchAdd(1, .monotonic);
    return S.index.cmpxchgStrong(unassigned, new, .acq_rel, .acquire) orelse new;
}

const TestLog = struct {
    var deinit_order: [4]u8 = undefined;
    var deinit_count: usize = 0;

    fn record(name: u8) void {
        deinit_order[deinit_count] = name;
        deinit_count += 1;
    }
};

const TestA = struct {
    value: usize = 1,
    pub fn deinit(_: *TestA, _: std.mem.Allocator) void {
        TestLog.record('a');
    }
};

const TestB = struct {
    list: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *TestB, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        TestLog.record('b');
    }
};

test "states are created lazily from their defaults and are separate per context" {
    TestLog.deinit_count = 0;
    const one = try create(std.testing.allocator);
    const two = try create(std.testing.allocator);

    try std.testing.expectEqual(1, one.state(TestA).value);
    one.state(TestA).value = 7;
    try one.state(TestB).list.appendSlice(std.testing.allocator, "abc");
    try std.testing.expectEqual(7, one.state(TestA).value);
    try std.testing.expectEqual(1, two.state(TestA).value);
    try std.testing.expectEqual(0, two.state(TestB).list.items.len);

    one.destroy();
    two.destroy();
}

test "states are freed in the reverse order of creation" {
    TestLog.deinit_count = 0;
    const ctx = try create(std.testing.allocator);
    _ = ctx.state(TestB);
    _ = ctx.state(TestA);
    ctx.destroy();
    try std.testing.expectEqualStrings("ab", TestLog.deinit_order[0..TestLog.deinit_count]);
}

test "enter sets the current context and returns the previous one" {
    const ctx = try create(std.testing.allocator);
    defer ctx.destroy();
    try std.testing.expect(!is_current());
    const previous = enter(ctx);
    try std.testing.expectEqual(null, previous);
    try std.testing.expectEqual(ctx, current());
    _ = enter(previous);
    try std.testing.expect(!is_current());
}
