const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const remote = @import("remote");
const common = @import("common");

const log = std.log.scoped(.slave);

pid: ?tp.pid,

const module_name = @typeName(@This());
pub const Error = error{ OutOfMemory, ThespianSpawnFailed };
pub const proc_name = common.slave_name;
pub const master_name = common.master_name;

pub const StartSession = *const fn (allocator: std.mem.Allocator, env: tp.env) anyerror!tp.pid;

pub const Options = struct {
    renderer: []const u8,
    sessions: enum { one, many },
    start_session: StartSession,
};

pub fn spawn(allocator: std.mem.Allocator, ctx: *tp.context, eh: anytype, env: ?tp.env, path: []const u8, options: Options) !@This() {
    const args = try Process.Args.init(allocator, path, options);
    errdefer args.deinit();
    return .{ .pid = try ctx.spawn_link(args, Process.start, module_name, eh, env) };
}

pub fn create(allocator: std.mem.Allocator, path: []const u8, options: Options) Error!@This() {
    const args = try Process.Args.init(allocator, path, options);
    errdefer args.deinit();
    return .{ .pid = try tp.spawn_link(allocator, args, Process.start, module_name) };
}

pub fn deinit(self: *@This()) void {
    if (self.pid) |pid| {
        self.pid = null;
        pid.deinit();
    }
}

const Process = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,
    options: Options,
    connector: ?tp.pid = null,
    connection: ?tp.pid = null,
    sessions: std.ArrayList(tp.pid) = .empty,
    next_session: usize = 1,
    closing: bool = false,
    exit_reason: [256]u8 = undefined,
    exit_reason_len: usize = 0,
    receiver: tp.Receiver(*@This()),

    const Args = struct {
        allocator: std.mem.Allocator,
        path: [:0]const u8,
        options: Options,

        fn init(allocator: std.mem.Allocator, path: []const u8, options: Options) error{OutOfMemory}!Args {
            const path_z = try allocator.dupeSentinel(u8, path, 0);
            errdefer allocator.free(path_z);
            const renderer = try allocator.dupe(u8, options.renderer);
            return .{
                .allocator = allocator,
                .path = path_z,
                .options = .{ .renderer = renderer, .sessions = options.sessions, .start_session = options.start_session },
            };
        }

        fn deinit(self: Args) void {
            self.allocator.free(self.path);
            self.allocator.free(self.options.renderer);
        }
    };

    fn start(args: Args) tp.result {
        return init(args) catch |e| {
            log.err("connect to {s} failed: {t}", .{ args.path, e });
            return tp.exit_error(e, @errorReturnTrace());
        };
    }

    fn init(args: Args) !void {
        const self = args.allocator.create(@This()) catch |e| {
            args.deinit();
            return e;
        };
        self.* = .{
            .allocator = args.allocator,
            .path = args.path,
            .options = args.options,
            .receiver = .init(receive_fn, @This().deinit, self),
        };
        errdefer self.deinit();

        _ = tp.set_trap(true);
        tp.env.get().proc_set(proc_name, tp.self_pid().ref());
        self.connector = try remote.endpoint.unx.connect(self.allocator, self.path, .file, tp.self_pid().clone());
        tp.receive(&self.receiver);
    }

    fn deinit(self: *@This()) void {
        for (self.sessions.items) |session| session.deinit();
        self.sessions.deinit(self.allocator);
        if (self.connection) |p| p.deinit();
        if (self.connector) |p| p.deinit();
        self.allocator.free(self.path);
        self.allocator.free(self.options.renderer);
        self.allocator.destroy(self);
    }

    fn receive_fn(self: *@This(), from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive(from, m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) !void {
        var conn_id: tp.piid = .empty;
        var reason: []const u8 = "";
        var request_id: u64 = 0;
        var session_id: u64 = 0;
        var cmd: []const u8 = "";
        var args: cbor.Raw = .empty;
        var rows: i64 = 0;
        var cols: i64 = 0;

        if (self.is_connector(from) and try m.match(.{ "connected", tp.extract(&conn_id) })) {
            try self.connected(conn_id);
        } else if (try m.match(.{ "start_session", tp.extract(&request_id) })) {
            try self.start_session(from, request_id, null);
        } else if (try m.match(.{ "start_session", tp.extract(&request_id), tp.extract(&rows), tp.extract(&cols) })) {
            try self.start_session(from, request_id, .{ rows, cols });
        } else if (try m.match(.{ "stop_session", tp.extract(&request_id), tp.extract(&session_id) })) {
            const session = self.find_session(session_id) orelse return from.send(.{ "reply", request_id, .{ "error", "unknown session" } });
            try session.send(.{"quit"});
            try from.send(.{ "reply", request_id, "ok" });
        } else if (try m.match(.{ "request", tp.extract(&request_id), tp.extract(&session_id), tp.extract(&cmd), tp.extract(&args) })) {
            const session = self.find_session(session_id) orelse return from.send(.{ "reply", request_id, .{ "error", "unknown session" } });
            try session.send(.{ "cmd", cmd, args, .{ "reply", from.instance_id(), request_id } });
        } else if (try m.match(.{ "exit", tp.extract(&reason) }) or try m.match(.{ "exit", tp.extract(&reason), tp.more })) {
            return self.handle_exit(from, reason);
        } else {
            var buf: [256]u8 = undefined;
            log.warn("ignoring unexpected message: {s}", .{m.to_json(&buf) catch "(too large)"});
        }
    }

    fn connected(self: *@This(), conn_id: tp.piid) !void {
        const conn = tp.pid.from_id(conn_id) orelse return self.close("connection closed before the hello");
        self.connection = conn;
        try conn.link();
        try self.send_master(.{ "hello", common.build_version, self.options.renderer });
    }

    fn send_master(self: *@This(), msg: anytype) !void {
        const conn = self.connection orelse return;
        const self_id: remote.protocol.lpiid = .fromInt(tp.self_pid().instance_id().toInt());
        try conn.send(.{ "send", self_id, master_name, msg });
    }

    fn start_session(self: *@This(), from: tp.pid_ref, request_id: u64, size: ?struct { i64, i64 }) !void {
        if (self.options.sessions == .one and self.sessions.items.len > 0)
            return from.send(.{ "reply", request_id, .{ "error", "a session is running" } });
        const env = tp.env.get().clone();
        defer env.deinit();
        if (size) |rows_cols| {
            env.num_set("rows", rows_cols[0]);
            env.num_set("cols", rows_cols[1]);
        }
        var rc_socket_buf: [std.posix.PATH_MAX]u8 = undefined;
        const rc_socket = env.str("rc-socket");
        if (rc_socket.len > 0) {
            const base = if (std.mem.endsWith(u8, rc_socket, ".sock")) rc_socket[0 .. rc_socket.len - ".sock".len] else rc_socket;
            env.str_set("rc-socket", try std.fmt.bufPrint(&rc_socket_buf, "{s}-{d}.sock", .{ base, self.next_session }));
        }
        self.next_session += 1;
        const session = self.options.start_session(self.allocator, env) catch |e|
            return from.send(.{ "reply", request_id, .{ "error", @errorName(e) } });
        errdefer session.deinit();
        try self.sessions.append(self.allocator, session);
        try from.send(.{ "reply", request_id, .{ "session", session.instance_id().toInt() } });
    }

    fn find_session(self: *const @This(), session_id: u64) ?tp.pid_ref {
        for (self.sessions.items) |session| if (session.instance_id().toInt() == session_id) return session.ref();
        return null;
    }

    fn is_connector(self: *const @This(), from: tp.pid_ref) bool {
        const connector = self.connector orelse return false;
        return from.instance_id() == connector.instance_id();
    }

    fn handle_exit(self: *@This(), from: tp.pid_ref, reason: []const u8) !void {
        const id = from.instance_id();
        for (self.sessions.items, 0..) |session, i| if (id == session.instance_id()) {
            const session_id = session.instance_id().toInt();
            session.deinit();
            _ = self.sessions.swapRemove(i);
            try self.send_master(.{ "session_exited", session_id, reason });
            return self.exit_when_done();
        };
        if (self.connector) |connector| if (id == connector.instance_id()) {
            connector.deinit();
            self.connector = null;
            if (std.mem.eql(u8, reason, "normal")) return;
            var buf: [256]u8 = undefined;
            return self.close(std.fmt.bufPrint(&buf, "connect to {s} failed: {s}", .{ self.path, reason }) catch "connect failed");
        };
        if (self.connection) |connection| if (id == connection.instance_id()) {
            connection.deinit();
            self.connection = null;
            if (!std.mem.eql(u8, reason, "peer_closed")) log.info("connection to {s} closed: {s}", .{ self.path, reason });
            return self.close("normal");
        };
    }

    fn close(self: *@This(), reason: []const u8) !void {
        if (!self.closing) {
            self.closing = true;
            const len = @min(reason.len, self.exit_reason.len);
            @memcpy(self.exit_reason[0..len], reason[0..len]);
            self.exit_reason_len = len;
        }
        if (self.connection) |connection| connection.send(.{ "exit", "shutdown" }) catch {};
        if (self.connector) |connector| connector.send(.{"cancel"}) catch {};
        for (self.sessions.items) |session| session.send(.{"quit"}) catch {};
        return self.exit_when_done();
    }

    fn exit_when_done(self: *@This()) !void {
        if (!self.closing or self.sessions.items.len > 0) return;
        const reason = self.exit_reason[0..self.exit_reason_len];
        if (std.mem.eql(u8, reason, "normal")) return tp.exit_normal();
        return tp.exit(reason);
    }
};
