const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const root = @import("soft_root").root;

const Self = @This();
const file_name = "editorconfig_trusted";

pub const State = enum { trusted, rejected, asking };

allocator: std.mem.Allocator,
loaded: bool = false,
trusted: std.StringHashMapUnmanaged(void) = .empty,
rejected: std.StringHashMapUnmanaged(void) = .empty,
asking: ?[]const u8 = null,

pub fn init(allocator: std.mem.Allocator) Self {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Self) void {
    free_set(self.allocator, &self.trusted);
    free_set(self.allocator, &self.rejected);
    if (self.asking) |entry| self.allocator.free(entry);
}

fn free_set(allocator: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var keys = set.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    set.deinit(allocator);
}

pub fn check(self: *Self, key: []const u8, value: cbor.Raw, abs_path: []const u8) error{ OutOfMemory, JsonEncodeFailed }!State {
    if (!self.loaded) self.load();
    const entry = try make_entry(self.allocator, key, value);
    const state: ?State = if (self.trusted.contains(entry))
        .trusted
    else if (self.rejected.contains(entry))
        .rejected
    else if (self.asking != null)
        .asking
    else
        null;
    if (state) |s| {
        self.allocator.free(entry);
        return s;
    }
    self.asking = entry;
    tp.self_pid().send(.{ "cmd", "editorconfig_confirm", .{abs_path} }) catch |e| std.log.err("editorconfig_confirm: {t}", .{e});
    return .asking;
}

fn make_entry(allocator: std.mem.Allocator, key: []const u8, value: cbor.Raw) error{ OutOfMemory, JsonEncodeFailed }![]const u8 {
    const json = cbor.toJsonAlloc(allocator, value.bytes) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.JsonEncodeFailed,
    };
    defer allocator.free(json);
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ key, json });
}

pub fn answer(self: *Self, entry: []const u8, state: State) error{OutOfMemory}!void {
    const asking = self.asking orelse return;
    if (!std.mem.eql(u8, asking, entry)) return;
    self.asking = null;
    switch (state) {
        .trusted => {
            self.load();
            try self.add(&self.trusted, asking);
            self.save();
        },
        .rejected => try self.add(&self.rejected, asking),
        .asking => unreachable,
    }
}

fn add(self: *Self, set: *std.StringHashMapUnmanaged(void), entry: []const u8) error{OutOfMemory}!void {
    const gop = set.getOrPut(self.allocator, entry) catch |e| {
        self.allocator.free(entry);
        return e;
    };
    if (gop.found_existing) self.allocator.free(entry);
}

fn file_path(buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}{c}{s}", .{ try root.get_state_dir(null), std.fs.path.sep, file_name });
}

fn load(self: *Self) void {
    self.loaded = true;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = file_path(&path_buf) catch return;
    const content = std.Io.Dir.cwd().readFileAlloc(root.get_io(), path, self.allocator, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return std.log.err("{s}: {t}", .{ file_name, e }),
    };
    defer self.allocator.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or self.trusted.contains(line)) continue;
        const entry = self.allocator.dupe(u8, line) catch return;
        self.add(&self.trusted, entry) catch return;
    }
}

fn save(self: *Self) void {
    self.write() catch |e| std.log.err("{s}: {t}", .{ file_name, e });
}

fn write(self: *Self) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try file_path(&path_buf);
    const io = root.get_io();
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var keys = self.trusted.keyIterator();
    while (keys.next()) |key| try writer.interface.print("{s}\n", .{key.*});
    try writer.interface.flush();
}
