const std = @import("std");
const builtin = @import("builtin");
const tp = @import("thespian");
const cbor = @import("cbor");
const remote = @import("remote");
const common = @import("common");
const RcServer = @import("RcServer");
const RcClient = @import("RcClient");
const Slave = @import("Slave");

test {
    std.testing.refAllDecls(RcServer);
    std.testing.refAllDecls(RcClient);
    std.testing.refAllDecls(Slave);
}

const ServerTest = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    server: RcServer,
    connector: ?tp.pid = null,
    client_conn: ?tp.pid = null,
    answered: bool = false,
    receiver: tp.Receiver(*@This()),

    const Args = struct { allocator: std.mem.Allocator, path: [:0]const u8 };

    fn start(args: Args) tp.result {
        return init(args) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn init(args: Args) !void {
        _ = tp.set_trap(true);
        const self = try args.allocator.create(@This());
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .server = try RcServer.create(args.allocator, args.path),
            .receiver = .init(receive_fn, deinit, self),
        };
        errdefer self.deinit();
        try self.server.pid.?.send(.{"sync"});
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        if (self.client_conn) |p| p.deinit();
        if (self.connector) |p| p.deinit();
        self.server.deinit();
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        var conn_id: tp.piid = .empty;
        var args: cbor.Raw = .empty;
        var reply_piid: tp.piid = .empty;
        var reply_id: u64 = 0;

        if (self.server.pid) |server| if (from.instance_id() == server.instance_id() and try m.match(.{ "exit", tp.more })) {
            if (!self.answered) return tp.exit("server exited before the request was answered");
            if (!try m.match(.{ "exit", "normal" })) return tp.exit("server treated an injected connection as real");
            return tp.exit("success");
        };

        if (try m.match(.{"synced"})) {
            self.connector = try remote.endpoint.unx.connect(self.allocator, self.path, .file, tp.self_pid().clone());
        } else if (try m.match(.{ "connected", tp.extract(&conn_id) })) {
            self.client_conn = tp.pid.from_id(conn_id) orelse return tp.unexpected(m);
            const my_id = remote.protocol.lpiid.fromInt(tp.self_pid().instance_id().toInt());
            try self.client_conn.?.send(.{ "send", my_id, common.service_name, .{ "connected", tp.self_pid().instance_id() } });
            try self.client_conn.?.send(.{ "send", my_id, common.service_name, .{"shutdown"} });
            try self.client_conn.?.send(.{ "send", my_id, common.service_name, .{ "request", 7, "navigate", .{ .file = "foo.zig", .line = 3 } } });
        } else if (try m.match(.{ "cmd", "navigate", tp.extract(&args), .{ "reply", tp.extract(&reply_piid), tp.extract(&reply_id) } })) {
            try expect_navigate_args(args);
            if (reply_id != 7) return tp.unexpected(m);
            try send_reply(reply_piid, reply_id, "ok");
        } else if (try m.match(.{ "reply", 7, "ok" })) {
            self.answered = true;
            try self.server.pid.?.send(.{"shutdown"});
        } else if (try m.match(.{ "exit", "normal" })) {
            return;
        } else {
            return tp.unexpected(m);
        }
    }
};

test "rc_server: request is relayed to the parent and remote control messages are ignored" {
    const allocator = std.testing.allocator;
    std.testing.log_level = .err;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_rc_test_{d}.sock", .{get_pid()});
    defer allocator.free(path);

    var success = false;
    var exit_handler = tp.make_exit_handler(&success, struct {
        fn handle(ok: *bool, status: []const u8) void {
            ok.* = std.mem.eql(u8, status, "success");
        }
    }.handle);

    _ = try ctx.spawn_link(ServerTest.Args{ .allocator = allocator, .path = path }, ServerTest.start, "rc_server_test", &exit_handler, null);
    ctx.run();

    try std.testing.expect(success);
    try std.testing.expect(!socket_file_exists(path));
}

fn expect_navigate_args(args: cbor.Raw) !void {
    var expected_buf: [64]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buf);
    try cbor.writeValue(&expected, .{ .file = "foo.zig", .line = 3 });
    if (!std.mem.eql(u8, expected.buffered(), args.bytes)) return error.UnexpectedNavigateArgs;
}

fn expect_tracked_navigate_args(args: cbor.Raw) !void {
    var expected_buf: [64]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buf);
    try cbor.writeValue(&expected, .{ .file = "foo.zig", .line = 3, .track = RcClient.Track.full });
    if (!std.mem.eql(u8, expected.buffered(), args.bytes)) return error.UnexpectedNavigateArgs;
}

fn send_reply(piid: tp.piid, id: u64, payload: anytype) !void {
    const pid = tp.pid.from_id(piid) orelse return error.ReplyTargetGone;
    defer pid.deinit();
    try pid.send(.{ "reply", id, payload });
}

fn socket_file_exists(path: [:0]const u8) bool {
    std.Io.Dir.accessAbsolute(std.testing.io, path, .{}) catch return false;
    return true;
}

fn get_pid() u32 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

fn socket_path(allocator: std.mem.Allocator, comptime name: []const u8, args: anytype) ![:0]const u8 {
    if (builtin.os.tag != .windows) return std.fmt.allocPrintSentinel(allocator, "/tmp/" ++ name, args, 0);
    const temp = try std.testing.environ.getAlloc(allocator, "TEMP");
    defer allocator.free(temp);
    return std.fmt.allocPrintSentinel(allocator, "{s}\\" ++ name, .{temp} ++ args, 0);
}

const ClientTest = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    scenario: Scenario,
    server: ?RcServer = null,
    client: ?RcClient = null,
    server_exited: bool = false,
    client_exited: bool = false,
    navigated: bool = false,
    receiver: tp.Receiver(*@This()),

    const Scenario = enum { relay_then_server_shutdown, client_shutdown, connect_failure, no_wait, track, track_discard };

    const Args = struct { allocator: std.mem.Allocator, path: [:0]const u8, scenario: Scenario };

    fn start(args: Args) tp.result {
        return init(args) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn init(args: Args) !void {
        _ = tp.set_trap(true);
        const self = try args.allocator.create(@This());
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .scenario = args.scenario,
            .receiver = .init(receive_fn, deinit, self),
        };
        errdefer self.deinit();
        switch (args.scenario) {
            .connect_failure => self.client = try RcClient.create(args.allocator, args.path, .{}),
            else => {
                self.server = try RcServer.create(args.allocator, args.path);
                try self.server.?.pid.?.send(.{"sync"});
            },
        }
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        if (self.client) |*c| c.deinit();
        if (self.server) |*s| s.deinit();
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        var args: cbor.Raw = .empty;
        var reason: []const u8 = "";
        var reply_piid: tp.piid = .empty;
        var reply_id: u64 = 0;

        if (try m.match(.{"synced"})) {
            self.client = try RcClient.create(self.allocator, self.path, .{ .track = if (self.scenario == .track or self.scenario == .track_discard) .full else .none });
            if (self.scenario == .relay_then_server_shutdown)
                try self.client.?.pid.?.send(.{ "cmd", "navigate", .{ .file = "foo.zig", .line = 3 }, .{ "reply", tp.self_pid().instance_id(), 1 } })
            else
                try self.client.?.navigate(.{ .file = "foo.zig", .line = 3 });
            if (self.scenario != .relay_then_server_shutdown and self.scenario != .client_shutdown) try self.client.?.disconnect();
        } else if (try m.match(.{ "cmd", "navigate", tp.extract(&args), .{ "reply", tp.extract(&reply_piid), tp.extract(&reply_id) } })) {
            if (self.scenario == .track or self.scenario == .track_discard) {
                try expect_tracked_navigate_args(args);
                try send_reply(reply_piid, reply_id, "ok");
                try send_reply(reply_piid, reply_id, .{ "navigation", "complete", .{ "BUFID", 42 }, "foo.zig" });
                if (self.scenario == .track)
                    try send_reply(reply_piid, reply_id, .{ "buffer", "saved", .{ "BUFID", 42 }, "foo.zig" })
                else
                    try send_reply(reply_piid, reply_id, .{ "buffer", "discarded", .{ "BUFID", 42 }, "foo.zig" });
                try send_reply(reply_piid, reply_id, .{ "buffer", "hidden", .{ "BUFID", 42 }, "foo.zig" });
                self.navigated = true;
                return;
            }
            try expect_navigate_args(args);
            try send_reply(reply_piid, reply_id, "ok");
            self.navigated = true;
            switch (self.scenario) {
                .relay_then_server_shutdown => {},
                .client_shutdown => self.client.?.pid.?.send(.{"shutdown"}) catch {},
                .connect_failure => return tp.unexpected(m),
                .no_wait, .track, .track_discard => {},
            }
        } else if (self.scenario == .relay_then_server_shutdown and try m.match(.{ "reply", 1, "ok" })) {
            self.server.?.pid.?.send(.{"shutdown"}) catch {};
        } else if (try m.match(.{ "exit", tp.extract(&reason) }) or try m.match(.{ "exit", tp.extract(&reason), tp.more })) {
            if (self.client) |c| if (c.pid) |p| if (p.instance_id() == from.instance_id()) {
                self.client_exited = true;
                const normal = std.mem.eql(u8, reason, "normal");
                switch (self.scenario) {
                    .connect_failure => return if (normal) tp.exit("connect did not fail") else tp.exit("success"),
                    .client_shutdown => {
                        if (!normal) return tp.exit("client shutdown not normal");
                        self.server.?.pid.?.send(.{"shutdown"}) catch {};
                    },
                    .relay_then_server_shutdown => if (!normal) return tp.exit("client disconnect not normal"),
                    .no_wait, .track, .track_discard => {
                        if (self.scenario == .track_discard) {
                            if (!std.mem.eql(u8, reason, RcClient.exit_failed)) return tp.exit("discarded buffer did not fail the client");
                        } else if (!normal) return tp.exit("client exit not normal");
                        if (!self.navigated) return tp.exit("client exited before request was delivered");
                        self.server.?.pid.?.send(.{"shutdown"}) catch {};
                    },
                }
            };
            if (self.server) |s| if (s.pid) |p| if (p.instance_id() == from.instance_id()) {
                self.server_exited = true;
                if (!std.mem.eql(u8, reason, "normal")) return tp.exit("server exit not normal");
            };
            if (self.server_exited and self.client_exited) return tp.exit("success");
        } else {
            return tp.unexpected(m);
        }
    }
};

fn run_client_test(scenario: ClientTest.Scenario) !void {
    const allocator = std.testing.allocator;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_rc_client_test_{d}_{t}.sock", .{ get_pid(), scenario });
    defer allocator.free(path);

    var status_buf: [128]u8 = undefined;
    var status: []const u8 = "";
    const Status = struct { buf: *[128]u8, out: *[]const u8 };
    var exit_handler = tp.make_exit_handler(Status{ .buf = &status_buf, .out = &status }, struct {
        fn handle(s: Status, msg: []const u8) void {
            const n = @min(msg.len, s.buf.len);
            @memcpy(s.buf[0..n], msg[0..n]);
            s.out.* = s.buf[0..n];
        }
    }.handle);

    _ = try ctx.spawn_link(ClientTest.Args{ .allocator = allocator, .path = path, .scenario = scenario }, ClientTest.start, "rc_client_test", &exit_handler, null);
    ctx.run();

    try std.testing.expectEqualStrings("success", status);
    try std.testing.expect(!socket_file_exists(path));
}

test "rc_client: navigate is relayed and server shutdown disconnects the client" {
    try run_client_test(.relay_then_server_shutdown);
}

test "rc_client: client shutdown disconnects cleanly" {
    try run_client_test(.client_shutdown);
}

test "rc_client: connect failure exits the client with an error" {
    try run_client_test(.connect_failure);
}

test "rc_client: disconnect after queued requests are delivered" {
    try run_client_test(.no_wait);
}

test "rc_client: tracked navigation ends when the buffer is hidden" {
    try run_client_test(.track);
}

test "rc_client: discarding a tracked buffer fails the client" {
    try run_client_test(.track_discard);
}

const FakeSession = struct {
    allocator: std.mem.Allocator,
    rows: u16,
    cols: u16,
    receiver: tp.Receiver(*@This()),

    const Args = struct { allocator: std.mem.Allocator, rows: u16, cols: u16 };

    fn spawn(allocator: std.mem.Allocator, env: tp.env) anyerror!tp.pid {
        return tp.spawn_link_env(allocator, Args{ .allocator = allocator, .rows = @intCast(env.num("rows")), .cols = @intCast(env.num("cols")) }, start, "fake_session", env);
    }

    fn start(args: Args) tp.result {
        const self = args.allocator.create(@This()) catch |e| return tp.exit_error(e, @errorReturnTrace());
        self.* = .{ .allocator = args.allocator, .rows = args.rows, .cols = args.cols, .receiver = .init(receive, deinit, self) };
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        self.allocator.destroy(self);
    }

    fn receive(self: *@This(), _: tp.pid_ref, m: tp.message) tp.result {
        var reply_piid: tp.piid = .empty;
        var reply_id: u64 = 0;
        if (try m.match(.{ "cmd", "get_focus", tp.any, .{ "reply", tp.extract(&reply_piid), tp.extract(&reply_id) } }))
            return send_reply(reply_piid, reply_id, .{ "focus", "home" }) catch |e| tp.exit_error(e, @errorReturnTrace());
        if (try m.match(.{ "cmd", "get_session", tp.any, .{ "reply", tp.extract(&reply_piid), tp.extract(&reply_id) } }))
            return send_reply(reply_piid, reply_id, .{ self.rows, self.cols }) catch |e| tp.exit_error(e, @errorReturnTrace());
        if (try m.match(.{ "cmd", "crash", tp.any, tp.any }))
            return tp.exit("crashed");
        if (try m.match(.{"quit"}))
            return tp.exit_normal();
        return tp.unexpected(m);
    }
};

const MasterTest = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    listener: ?tp.pid = null,
    conn: ?tp.pid = null,
    slave: ?Slave = null,
    session_id: u64 = 0,
    stopped: bool = false,
    receiver: tp.Receiver(*@This()),

    const Args = struct { allocator: std.mem.Allocator, path: [:0]const u8 };

    fn start(args: Args) tp.result {
        return init(args) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn init(args: Args) !void {
        _ = tp.set_trap(true);
        const self = try args.allocator.create(@This());
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .receiver = .init(receive_fn, deinit, self),
        };
        errdefer self.deinit();
        tp.env.get().proc_set(Slave.master_name, tp.self_pid().ref());
        self.listener = try remote.endpoint.unx.listen(self.allocator, self.path, .file, tp.self_pid().clone());
        try self.listener.?.send(.{ "get", "path" });
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        if (self.slave) |*slave| slave.deinit();
        if (self.conn) |p| p.deinit();
        if (self.listener) |p| p.deinit();
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        var conn_id: tp.piid = .empty;
        var version: []const u8 = "";
        var renderer: []const u8 = "";
        var session_id: u64 = 0;

        if (self.slave) |*slave| if (slave.pid) |pid| if (from.instance_id() == pid.instance_id() and try m.match(.{ "exit", tp.more })) {
            slave.deinit();
            self.slave = null;
            if (self.listener) |listener| listener.send(.{"close"}) catch {};
            if (!self.stopped) return tp.exit("slave exited before the session stopped");
            if (!try m.match(.{ "exit", "normal" })) return tp.exit("slave did not exit normally on master close");
            return tp.exit("success");
        };

        if (try m.match(.{ "path", tp.any })) {
            self.slave = try Slave.create(self.allocator, self.path, .{ .renderer = "headless", .sessions = .one, .start_session = FakeSession.spawn });
        } else if (try m.match(.{ "connected", tp.extract(&conn_id) })) {
            const conn = tp.pid.from_id(conn_id) orelse return tp.unexpected(m);
            self.conn = conn;
            try conn.link();
        } else if (try m.match(.{ "hello", tp.extract(&version), tp.extract(&renderer) })) {
            if (!std.mem.eql(u8, version, common.build_version)) return tp.exit("wrong version in hello");
            if (!std.mem.eql(u8, renderer, "headless")) return tp.exit("wrong renderer in hello");
            try self.send_slave(.{ "start_session", 1 });
        } else if (try m.match(.{ "reply", 1, .{ "session", tp.extract(&session_id) } })) {
            self.session_id = session_id;
            try self.send_slave(.{ "start_session", 2 });
        } else if (try m.match(.{ "reply", 2, .{ "error", tp.string } })) {
            try self.send_slave(.{ "request", 3, self.session_id, "get_focus", .{} });
        } else if (try m.match(.{ "reply", 3, .{ "focus", "home" } })) {
            try self.send_slave(.{ "stop_session", 4, self.session_id });
        } else if (try m.match(.{ "reply", 4, "ok" })) {
            return;
        } else if (try m.match(.{ "session_exited", tp.extract(&session_id), "normal" })) {
            if (session_id != self.session_id) return tp.unexpected(m);
            self.stopped = true;
            try self.conn.?.send(.{ "exit", "shutdown" });
        } else if (try m.match(.{ "exit", tp.more })) {
            return;
        } else {
            return tp.unexpected(m);
        }
    }

    fn send_slave(self: *@This(), msg: anytype) !void {
        const conn = self.conn orelse return error.NotConnected;
        const my_id = remote.protocol.lpiid.fromInt(tp.self_pid().instance_id().toInt());
        try conn.send(.{ "send", my_id, Slave.proc_name, msg });
    }
};

test "slave: hello, one session at a time, a relayed request, and exit when the master closes" {
    const allocator = std.testing.allocator;
    std.testing.log_level = .err;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_slave_test_{d}.sock", .{get_pid()});
    defer allocator.free(path);

    var success = false;
    var exit_handler = tp.make_exit_handler(&success, struct {
        fn handle(ok: *bool, status: []const u8) void {
            ok.* = std.mem.eql(u8, status, "success");
        }
    }.handle);

    _ = try ctx.spawn_link(MasterTest.Args{ .allocator = allocator, .path = path }, MasterTest.start, "slave_test", &exit_handler, null);
    ctx.run();

    try std.testing.expect(success);
}

test "slave: connect failure exits the slave with an error" {
    const allocator = std.testing.allocator;
    std.testing.log_level = .err;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_slave_missing_{d}.sock", .{get_pid()});
    defer allocator.free(path);

    var status: [256]u8 = undefined;
    var status_len: usize = 0;
    const Result = struct { buf: *[256]u8, len: *usize };
    var exit_handler = tp.make_exit_handler(Result{ .buf = &status, .len = &status_len }, struct {
        fn handle(r: Result, msg: []const u8) void {
            const n = @min(msg.len, r.buf.len);
            @memcpy(r.buf[0..n], msg[0..n]);
            r.len.* = n;
        }
    }.handle);

    var slave = try Slave.spawn(allocator, &ctx, &exit_handler, null, path, .{ .renderer = "headless", .sessions = .one, .start_session = FakeSession.spawn });
    defer slave.deinit();
    ctx.run();

    try std.testing.expect(std.mem.startsWith(u8, status[0..status_len], "connect to "));
}

const ServerSlaveTest = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    server: RcServer,
    slave: ?Slave = null,
    timer: ?tp.timeout = null,
    server_shutdown: bool = false,
    slave_exited: bool = false,
    receiver: tp.Receiver(*@This()),

    const Args = struct { allocator: std.mem.Allocator, path: [:0]const u8 };
    const connect_delay_ms = 100;

    fn start(args: Args) tp.result {
        return init(args) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn init(args: Args) !void {
        _ = tp.set_trap(true);
        const self = try args.allocator.create(@This());
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .server = try RcServer.create(args.allocator, args.path),
            .receiver = .init(receive_fn, deinit, self),
        };
        errdefer self.deinit();
        try self.server.pid.?.send(.{"sync"});
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        if (self.timer) |*t| t.deinit();
        if (self.slave) |*slave| slave.deinit();
        self.server.deinit();
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        if (self.slave) |*slave| if (slave.pid) |pid| if (from.instance_id() == pid.instance_id() and try m.match(.{ "exit", tp.more })) {
            slave.deinit();
            self.slave = null;
            if (!self.server_shutdown) return tp.exit("slave exited while the server was running");
            if (!try m.match(.{ "exit", "normal" })) return tp.exit("slave did not exit normally on server shutdown");
            self.slave_exited = true;
            return self.done();
        };
        if (self.server.pid) |server| if (from.instance_id() == server.instance_id() and try m.match(.{ "exit", tp.more })) {
            if (!try m.match(.{ "exit", "normal" })) return tp.exit("server did not exit normally");
            self.server.deinit();
            return self.done();
        };

        if (try m.match(.{"synced"})) {
            self.slave = try Slave.create(self.allocator, self.path, .{ .renderer = "headless", .sessions = .one, .start_session = FakeSession.spawn });
            self.timer = try tp.timeout.init_ms(connect_delay_ms, tp.message.fmt(.{"shutdown_server"}));
        } else if (try m.match(.{"shutdown_server"})) {
            self.server_shutdown = true;
            try self.server.pid.?.send(.{"shutdown"});
        } else if (try m.match(.{ "exit", tp.more })) {
            return;
        } else {
            return tp.unexpected(m);
        }
    }

    fn done(self: *@This()) !void {
        if (self.slave_exited and self.server.pid == null) return tp.exit("success");
    }
};

test "rc_server: a slave stays connected and exits normally on server shutdown" {
    const allocator = std.testing.allocator;
    std.testing.log_level = .err;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_rc_slave_test_{d}.sock", .{get_pid()});
    defer allocator.free(path);

    var success = false;
    var exit_handler = tp.make_exit_handler(&success, struct {
        fn handle(ok: *bool, status: []const u8) void {
            ok.* = std.mem.eql(u8, status, "success");
        }
    }.handle);

    _ = try ctx.spawn_link(ServerSlaveTest.Args{ .allocator = allocator, .path = path }, ServerSlaveTest.start, "rc_server_slave_test", &exit_handler, null);
    ctx.run();

    try std.testing.expect(success);
    try std.testing.expect(!socket_file_exists(path));
}

const ManySessionsTest = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    listener: ?tp.pid = null,
    conn: ?tp.pid = null,
    slave: ?Slave = null,
    sessions: [2]u64 = .{ 0, 0 },
    answers: usize = 0,
    receiver: tp.Receiver(*@This()),

    const Args = struct { allocator: std.mem.Allocator, path: [:0]const u8 };

    fn start(args: Args) tp.result {
        return init(args) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn init(args: Args) !void {
        _ = tp.set_trap(true);
        const self = try args.allocator.create(@This());
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .receiver = .init(receive_fn, deinit, self),
        };
        errdefer self.deinit();
        tp.env.get().proc_set(Slave.master_name, tp.self_pid().ref());
        self.listener = try remote.endpoint.unx.listen(self.allocator, self.path, .file, tp.self_pid().clone());
        try self.listener.?.send(.{ "get", "path" });
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        if (self.slave) |*slave| slave.deinit();
        if (self.conn) |p| p.deinit();
        if (self.listener) |p| p.deinit();
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        var conn_id: tp.piid = .empty;
        var session_id: u64 = 0;
        var rows: u16 = 0;
        var cols: u16 = 0;

        if (self.slave) |*slave| if (slave.pid) |pid| if (from.instance_id() == pid.instance_id() and try m.match(.{ "exit", tp.more })) {
            slave.deinit();
            self.slave = null;
            if (self.listener) |listener| listener.send(.{"close"}) catch {};
            if (self.answers != 3) return tp.exit("slave exited before the sessions answered");
            if (!try m.match(.{ "exit", "normal" })) return tp.exit("slave did not exit normally on master close");
            return tp.exit("success");
        };

        if (try m.match(.{ "path", tp.any })) {
            self.slave = try Slave.create(self.allocator, self.path, .{ .renderer = "headless", .sessions = .many, .start_session = FakeSession.spawn });
        } else if (try m.match(.{ "connected", tp.extract(&conn_id) })) {
            const conn = tp.pid.from_id(conn_id) orelse return tp.unexpected(m);
            self.conn = conn;
            try conn.link();
        } else if (try m.match(.{ "hello", tp.string, tp.string })) {
            try self.send_slave(.{ "start_session", 1, 30, 100 });
            try self.send_slave(.{ "start_session", 2, 40, 120 });
        } else if (try m.match(.{ "reply", 1, .{ "session", tp.extract(&session_id) } })) {
            self.sessions[0] = session_id;
            try self.send_slave(.{ "request", 3, session_id, "get_session", .{} });
        } else if (try m.match(.{ "reply", 2, .{ "session", tp.extract(&session_id) } })) {
            self.sessions[1] = session_id;
            try self.send_slave(.{ "request", 4, session_id, "get_session", .{} });
        } else if (try m.match(.{ "reply", 3, .{ tp.extract(&rows), tp.extract(&cols) } })) {
            if (rows != 30 or cols != 100) return tp.exit("wrong size in session 1");
            try self.answered();
        } else if (try m.match(.{ "reply", 4, .{ tp.extract(&rows), tp.extract(&cols) } })) {
            if (rows != 40 or cols != 120) return tp.exit("wrong size in session 2");
            try self.answered();
        } else if (try m.match(.{ "session_exited", tp.extract(&session_id), "crashed" })) {
            if (session_id != self.sessions[0]) return tp.exit("wrong session exited");
            try self.send_slave(.{ "request", 5, self.sessions[1], "get_session", .{} });
        } else if (try m.match(.{ "reply", 5, .{ tp.extract(&rows), tp.extract(&cols) } })) {
            if (rows != 40 or cols != 120) return tp.exit("wrong size in session 2 after session 1 crashed");
            self.answers += 1;
            try self.conn.?.send(.{ "exit", "shutdown" });
        } else if (try m.match(.{ "exit", tp.more })) {
            return;
        } else {
            return tp.unexpected(m);
        }
    }

    fn answered(self: *@This()) !void {
        self.answers += 1;
        if (self.answers < 2) return;
        if (self.sessions[0] == self.sessions[1]) return tp.exit("both sessions have the same id");
        try self.send_slave(.{ "request", 6, self.sessions[0], "crash", .{} });
    }

    fn send_slave(self: *@This(), msg: anytype) !void {
        const conn = self.conn orelse return error.NotConnected;
        const my_id = remote.protocol.lpiid.fromInt(tp.self_pid().instance_id().toInt());
        try conn.send(.{ "send", my_id, Slave.proc_name, msg });
    }
};

test "slave: many sessions at once, each with its own size, and one crash leaves the others running" {
    const allocator = std.testing.allocator;
    std.testing.log_level = .err;

    var ctx = try tp.context.init(allocator, .{});
    defer ctx.deinit();

    const path = try socket_path(allocator, "flow_slave_many_{d}.sock", .{get_pid()});
    defer allocator.free(path);

    var success = false;
    var exit_handler = tp.make_exit_handler(&success, struct {
        fn handle(ok: *bool, status: []const u8) void {
            ok.* = std.mem.eql(u8, status, "success");
        }
    }.handle);

    _ = try ctx.spawn_link(ManySessionsTest.Args{ .allocator = allocator, .path = path }, ManySessionsTest.start, "slave_many_test", &exit_handler, null);
    ctx.run();

    try std.testing.expect(success);
}
