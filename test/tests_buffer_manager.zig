const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const Buffer = @import("Buffer");
const EventHandler = @import("EventHandler");
const Manager = Buffer.Manager;

const a = std.testing.allocator;

const Event = struct {
    listener: u64,
    event: []const u8,
    buffer: Buffer.Id,
};

const Log = struct {
    events: [16]Event = undefined,
    names: [16][16]u8 = undefined,
    len: usize = 0,

    fn add(self: *Log, event: Event) void {
        const name = self.names[self.len][0..event.event.len];
        @memcpy(name, event.event);
        self.events[self.len] = event;
        self.events[self.len].event = name;
        self.len += 1;
    }

    fn items(self: *const Log) []const Event {
        return self.events[0..self.len];
    }
};

const Recorder = struct {
    id: u64,
    log: *Log,
    manager: *Manager,
    buffers: []const *Buffer,
    on_event: ?*const fn (self: *Recorder, event: []const u8, buffer: *Buffer) void = null,
    other: ?*Recorder = null,
    other_buffer: ?*Buffer = null,

    fn listener(self: *Recorder) Manager.Listener {
        return .{ .id = self.id, .track = .full, .target = .{ .event_handler = EventHandler.to_unowned(self) } };
    }

    pub fn receive(self: *Recorder, _: tp.pid_ref, m: tp.message) tp.result {
        var event: []const u8 = undefined;
        var buffer_id: Buffer.Id = undefined;
        var path: []const u8 = undefined;
        if (!(cbor.match(m.buf, .{ "buffer", cbor.extract(&event), cbor.extract(&buffer_id), cbor.extract(&path) }) catch false))
            return tp.exit("unexpected buffer event");
        const buffer = for (self.buffers) |b| {
            if (b.id == buffer_id) break b;
        } else return tp.exit("unknown buffer");
        self.log.add(.{ .listener = self.id, .event = event, .buffer = buffer_id });
        if (self.on_event) |f| f(self, event, buffer);
    }
};

const Fixture = struct {
    manager: Manager,
    buffers: [2]*Buffer,

    fn init(self: *Fixture) !void {
        self.manager = .init(a, true);
        const now = std.Io.Clock.real.now(std.testing.io);
        for (&self.buffers, 0..) |*buffer, i| {
            var name_buf: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "*test{d}*", .{i});
            buffer.* = try self.manager.open_scratch(name, "", now);
        }
    }

    fn deinit(self: *Fixture) void {
        self.manager.deinit();
    }

    fn id(self: *const Fixture, i: usize) Buffer.Id {
        return self.buffers[i].id;
    }
};

fn run_in_actor(comptime body: fn () anyerror!void) !void {
    var ctx = try tp.context.init(a, .{});
    defer ctx.deinit();
    const Result = struct { err: ?anyerror = error.TestDidNotRun };
    var result: Result = .{};
    var exit_handler = tp.make_exit_handler(&result, struct {
        fn handle(_: *Result, _: []const u8) void {}
    }.handle);
    _ = try ctx.spawn_link(&result, struct {
        fn start(r: *Result) tp.result {
            r.err = null;
            body() catch |e| {
                r.err = e;
            };
            return tp.exit_normal();
        }
    }.start, "buffer_manager_test", &exit_handler, null);
    ctx.run();
    if (result.err) |e| return e;
}

fn expectLog(expected: []const Event, log: *const Log) !void {
    try std.testing.expectEqual(expected.len, log.len);
    for (expected, log.items()) |e, actual| {
        try std.testing.expectEqual(e.listener, actual.listener);
        try std.testing.expectEqualStrings(e.event, actual.event);
        try std.testing.expectEqual(e.buffer, actual.buffer);
    }
}

test "buffer manager: event handler listeners get events in subscription order" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            var r2: Recorder = .{ .id = 2, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            try f.manager.add_listener(f.buffers[0], r1.listener());
            try f.manager.add_listener(f.buffers[0], r2.listener());
            try f.manager.add_listener(f.buffers[0], r1.listener());

            f.manager.discard_buffer(f.buffers[0]);
            f.manager.discard_buffer(f.buffers[1]);

            try expectLog(&.{
                .{ .listener = 1, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 2, .event = "discarded", .buffer = f.id(0) },
            }, &log);
        }
    }.body);
}

test "buffer manager: removed listener gets no more events" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            var r2: Recorder = .{ .id = 2, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            try f.manager.add_listener(f.buffers[0], r1.listener());
            try f.manager.add_listener(f.buffers[0], r2.listener());
            f.manager.remove_listener(f.buffers[0], r1.listener());

            f.manager.discard_buffer(f.buffers[0]);

            try expectLog(&.{
                .{ .listener = 2, .event = "discarded", .buffer = f.id(0) },
            }, &log);
        }
    }.body);
}

test "buffer manager: listener removed during dispatch does not get the event" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r2: Recorder = .{ .id = 2, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers, .other = &r2, .on_event = struct {
                fn handler(self: *Recorder, _: []const u8, buffer: *Buffer) void {
                    self.manager.remove_listener(buffer, self.other.?.listener());
                }
            }.handler };
            try f.manager.add_listener(f.buffers[0], r1.listener());
            try f.manager.add_listener(f.buffers[0], r2.listener());

            f.manager.discard_buffer(f.buffers[0]);

            try expectLog(&.{
                .{ .listener = 1, .event = "discarded", .buffer = f.id(0) },
            }, &log);
        }
    }.body);
}

test "buffer manager: re-entrant events are queued after the current event" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers, .other_buffer = f.buffers[1], .on_event = struct {
                fn handler(self: *Recorder, event: []const u8, buffer: *Buffer) void {
                    const other = self.other_buffer orelse return;
                    if (!std.mem.eql(u8, event, "discarded") or buffer == other) return;
                    self.other_buffer = null;
                    self.manager.discard_buffer(other);
                    self.manager.discard_buffer(buffer);
                }
            }.handler };
            var r2: Recorder = .{ .id = 2, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            var r3: Recorder = .{ .id = 3, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            try f.manager.add_listener(f.buffers[0], r1.listener());
            try f.manager.add_listener(f.buffers[0], r2.listener());
            try f.manager.add_listener(f.buffers[1], r3.listener());

            f.manager.discard_buffer(f.buffers[0]);

            try expectLog(&.{
                .{ .listener = 1, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 2, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 3, .event = "discarded", .buffer = f.id(1) },
                .{ .listener = 1, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 2, .event = "discarded", .buffer = f.id(0) },
            }, &log);
        }
    }.body);
}

test "buffer manager: listener send does not wrap scalar values" {
    try run_in_actor(struct {
        fn body() !void {
            const Capture = struct {
                buf: [64]u8 = undefined,
                len: usize = 0,
                pub fn receive(self: *@This(), _: tp.pid_ref, m: tp.message) tp.result {
                    @memcpy(self.buf[0..m.buf.len], m.buf);
                    self.len = m.buf.len;
                }
            };
            var capture: Capture = .{};
            const listener: Manager.Listener = .{ .id = 1, .track = .full, .target = .{ .event_handler = EventHandler.to_unowned(&capture) } };
            try std.testing.expect(listener.send("ok"));
            var expected_buf: [8]u8 = undefined;
            try std.testing.expectEqualSlices(u8, cbor.fmt(&expected_buf, "ok"), capture.buf[0..capture.len]);
        }
    }.body);
}

test "buffer manager: deleted buffer stays valid until reap" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            try f.manager.add_listener(f.buffers[0], r1.listener());

            f.manager.delete_buffer(f.buffers[0]);

            try expectLog(&.{
                .{ .listener = 1, .event = "deleted", .buffer = f.id(0) },
            }, &log);
            try std.testing.expect(f.manager.get_buffer_for_file("*test0*") == null);
            try std.testing.expectEqualStrings("*test0*", f.buffers[0].get_file_path());

            f.manager.delete_buffer(f.buffers[0]);
            try std.testing.expectEqual(1, log.len);

            f.manager.reap();
            f.manager.discard_buffer(f.buffers[1]);
            try std.testing.expectEqual(1, log.len);
        }
    }.body);
}

test "buffer manager: delete during dispatch delivers deleted after the current event" {
    try run_in_actor(struct {
        fn body() !void {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            var log: Log = .{};
            var r1: Recorder = .{ .id = 1, .log = &log, .manager = &f.manager, .buffers = &f.buffers, .on_event = struct {
                fn handler(self: *Recorder, event: []const u8, buffer: *Buffer) void {
                    if (std.mem.eql(u8, event, "discarded")) self.manager.delete_buffer(buffer);
                }
            }.handler };
            var r2: Recorder = .{ .id = 2, .log = &log, .manager = &f.manager, .buffers = &f.buffers };
            try f.manager.add_listener(f.buffers[0], r1.listener());
            try f.manager.add_listener(f.buffers[0], r2.listener());

            f.manager.discard_buffer(f.buffers[0]);

            try expectLog(&.{
                .{ .listener = 1, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 2, .event = "discarded", .buffer = f.id(0) },
                .{ .listener = 1, .event = "deleted", .buffer = f.id(0) },
                .{ .listener = 2, .event = "deleted", .buffer = f.id(0) },
            }, &log);
        }
    }.body);
}
