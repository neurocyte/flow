const std = @import("std");
const tp = @import("thespian");
const log = @import("log");
const cbor = @import("cbor");
const root = @import("soft_root").root;
const SessionContext = @import("SessionContext");

pub var log_execute: bool = false;
pub var context_check: ?*const fn () void = null;

pub const ID = usize;
pub const ID_unknown = std.math.maxInt(ID);

pub const Result = anyerror!void;

pub const Reply = struct {
    piid: tp.piid,
    id: u64,

    pub const State = enum {
        live,
        dead,

        pub fn check(self: @This()) Error!void {
            return switch (self) {
                .live => {},
                .dead => Error.Dead,
            };
        }
    };
    pub const Error = error{Dead};

    pub fn send(self: Reply, payload: anytype) State {
        const pid = tp.pid.from_id(self.piid) orelse return .dead;
        defer pid.deinit();
        pid.send(.{ "reply", self.id, payload }) catch return .dead;
        return .live;
    }
};

pub const Context = struct {
    args: tp.message = .{},
    io: std.Io,
    now: std.Io.Timestamp,
    reply: ?Reply = null,
    async_response: ?*bool = null,

    pub fn set_async_response(self: @This()) void {
        if (self.async_response) |p| p.* = true;
    }

    pub fn init(args: tp.message) @This() {
        const io = root.get_io();
        return .{
            .args = args,
            .io = io,
            .now = std.Io.Clock.real.now(io),
        };
    }

    pub fn empty() @This() {
        const io = root.get_io();
        return .{
            .io = io,
            .now = std.Io.Clock.real.now(io),
        };
    }

    pub fn empty_from(ctx: @This()) @This() {
        return .{
            .io = ctx.io,
            .now = ctx.now,
        };
    }

    pub fn fmt(value: anytype) Context {
        context_buffer.clearRetainingCapacity();
        cbor.writeValue(&context_buffer.writer, value) catch @panic("command.Context.fmt failed");
        return init(.{ .buf = context_buffer.written() });
    }

    fn fmtbuf(buf: []u8, value: anytype) error{CommandContextBufferNoSpaceLeft}!Context {
        var writer: std.Io.Writer = .fixed(buf);
        cbor.writeValue(&writer, value) catch |e| return switch (e) {
            error.WriteFailed => error.CommandContextBufferNoSpaceLeft,
        };
        return init(.{ .buf = writer.buffered() });
    }
};

const context_buffer_allocator = std.heap.c_allocator;
threadlocal var context_buffer: std.Io.Writer.Allocating = .init(context_buffer_allocator);
pub const fmt = Context.fmt;
pub const fmtbuf = Context.fmtbuf;

pub const Vtable = struct {
    id: ID = ID_unknown,
    name: []const u8,
    run: *const fn (self: *Vtable, ctx: Context) tp.result,
    meta: Metadata,
};

pub const Metadata = struct {
    description: []const u8 = &[_]u8{},
    arguments: []const ArgumentType = &[_]ArgumentType{},
    icon: ?[]const u8 = null,
};

pub const ArgumentType = enum {
    string,
    integer,
    float,
    boolean,
    object,
    array,
    any,
};

pub fn Closure(comptime T: type) type {
    return struct {
        vtbl: Vtable,
        f: FunT,
        data: T,

        ///The type signature of commands
        const FunT: type = *const fn (T, ctx: Context) Result;

        const Self = @This();

        pub fn init(f: FunT, data: T, name: []const u8, meta: Metadata) Self {
            return .{
                .vtbl = .{
                    .run = run,
                    .name = name,
                    .meta = meta,
                },
                .f = f,
                .data = data,
            };
        }

        pub fn register(self: *Self) !void {
            reAddCommand(get_name_id(self.vtbl.name), &self.vtbl) catch |e| return log.err("cmd", "reAddCommand", e);
        }

        pub fn unregister(self: *Self) void {
            const cmds = registered();
            if (self.vtbl.id < cmds.len and cmds[self.vtbl.id] == &self.vtbl)
                removeCommand(self.vtbl.id);
        }

        fn run(vtbl: *Vtable, ctx: Context) tp.result {
            const self: *Self = fromVtable(vtbl);
            return self.f(self.data, ctx) catch |e| tp.exit_error(e, @errorReturnTrace());
        }

        fn fromVtable(vtbl: *Vtable) *Self {
            return @fieldParentPtr("vtbl", vtbl);
        }
    };
}

const CommandTable = struct {
    commands: std.ArrayList(?*Vtable) = .empty,

    pub fn deinit(self: *CommandTable, allocator: std.mem.Allocator) void {
        self.commands.deinit(allocator);
    }
};

fn command_table() *std.ArrayList(?*Vtable) {
    return &SessionContext.current().state(CommandTable).commands;
}

pub fn registered() []const ?*Vtable {
    return command_table().items;
}

var command_names_mutex: std.Io.Mutex = .init;
var command_names: std.StringHashMap(ID) = std.StringHashMap(ID).init(command_table_allocator);
var command_name_list: std.ArrayList([]const u8) = .empty;
const command_table_allocator = std.heap.c_allocator;

fn lock_command_names() void {
    command_names_mutex.lockUncancelable(root.get_io());
}

fn unlock_command_names() void {
    command_names_mutex.unlock(root.get_io());
}

fn assignCommandId(name: []const u8) ID {
    const owned_name = command_table_allocator.dupe(u8, name) catch |e| std.debug.panic("assignCommandId: {t}", .{e});
    const id = command_name_list.items.len;
    command_name_list.append(command_table_allocator, owned_name) catch |e| std.debug.panic("assignCommandId: {t}", .{e});
    command_names.put(owned_name, id) catch |e| std.debug.panic("assignCommandId: {t}", .{e});
    return id;
}

fn reAddCommand(id: ID, cmd: *Vtable) !void {
    const cmds = registered();
    if (id < cmds.len and cmds[id] != null) return error.DuplicateCommand;
    cmd.id = id;
    setCommand(id, cmd);
}

fn setCommand(id: ID, cmd: *Vtable) void {
    const cmds = command_table();
    if (id >= cmds.items.len)
        cmds.appendNTimes(SessionContext.current().allocator, null, id + 1 - cmds.items.len) catch |e| std.debug.panic("addCommand: {t}", .{e});
    cmds.items[id] = cmd;
}

pub fn removeCommand(id: ID) void {
    command_table().items[id] = null;
}

pub fn execute(id: ID, name: []const u8, ctx: Context) tp.result {
    if (tp.env.get().enabled(tp.channel.debug)) trace: {
        var iter = ctx.args.buf;
        var len = cbor.decodeArrayHeader(&iter) catch break :trace;
        if (len < 1) {
            tp.trace(tp.channel.debug, .{ "command", "execute", id, get_name(id) });
        } else {
            var msg_cb: std.Io.Writer.Allocating = .init(command_table_allocator);
            defer msg_cb.deinit();
            const writer = &msg_cb.writer;
            cbor.writeArrayHeader(writer, 4 + len) catch break :trace;
            cbor.writeValue(writer, "command") catch break :trace;
            cbor.writeValue(writer, "execute") catch break :trace;
            cbor.writeValue(writer, id) catch break :trace;
            cbor.writeValue(writer, get_name(id)) catch break :trace;
            while (len > 0) : (len -= 1) {
                var arg: []const u8 = undefined;
                if (cbor.matchValue(&iter, cbor.extract_cbor(&arg)) catch break :trace)
                    writer.writeAll(arg) catch break :trace;
            }
            const msg: tp.message = .{ .buf = msg_cb.written() };
            tp.trace(tp.channel.debug, msg);
        }
    }
    if (context_check) |check| check();
    const cmds = registered();
    if (id >= cmds.len)
        return notFoundError(id, name);
    const cmd = cmds[id];
    if (cmd) |p| {
        if (log_execute) {
            var buf: [tp.max_message_size]u8 = undefined;
            log.print("cmd", "execute({d}) {s} {s}", .{ id, p.name, if (ctx.args.buf.len > 0) ctx.args.to_json(&buf) catch "(error)" else "" });
        }
        return p.run(p, ctx);
    } else {
        return notFoundError(id, name);
    }
}

pub fn get_id(name: []const u8) ?ID {
    const id = find_name_id(name) orelse return null;
    const cmds = registered();
    return if (id < cmds.len and cmds[id] != null) id else null;
}

fn find_name_id(name: []const u8) ?ID {
    lock_command_names();
    defer unlock_command_names();
    return command_names.get(name);
}

pub fn get_name_id(name: []const u8) ID {
    lock_command_names();
    defer unlock_command_names();
    return command_names.get(name) orelse assignCommandId(name);
}

pub fn get_name(id: ID) ?[]const u8 {
    lock_command_names();
    defer unlock_command_names();
    if (tp.env.get().enabled(tp.channel.debug)) {
        const cmds = registered();
        if (id >= command_name_list.items.len)
            tp.trace(tp.channel.debug, .{ "command", "get_name", "too large", id })
        else if (id >= cmds.len or cmds[id] == null)
            tp.trace(tp.channel.debug, .{ "command", "get_name", "null", id });
    }
    return if (id < command_name_list.items.len) command_name_list.items[id] else null;
}

pub fn get_id_cache(name: []const u8, cached_id: *?ID) ID {
    const id = get_name_id(name);
    cached_id.* = id;
    return id;
}

fn get_registered(id: ID) ?*Vtable {
    const cmds = registered();
    return if (id < cmds.len) cmds[id] else null;
}

pub fn get_description(id: ID) ?[]const u8 {
    return (get_registered(id) orelse return null).meta.description;
}

pub fn get_arguments(id: ID) ?[]const ArgumentType {
    return (get_registered(id) orelse return null).meta.arguments;
}

pub fn get_icon(id: ID) ?[]const u8 {
    return (get_registered(id) orelse return null).meta.icon;
}

const suppressed_errors = std.StaticStringMap(void).initComptime(.{
    .{ "clear_diagnostics", void },
    .{ "completion_overlay_cancel", void },
    .{ "palette_menu_cancel", void },
});

pub fn executeName(name: []const u8, ctx: Context) tp.result {
    const id = find_name_id(name) orelse return notFoundError(null, name);
    return execute(id, name, ctx);
}

fn notFoundError(id: ?ID, name: []const u8) !void {
    if (suppressed_errors.has(name)) return;
    return if (id) |id_|
        tp.exit_fmt("CommandNotFound: {s}({d})", .{ name, id_ })
    else
        tp.exit_fmt("CommandNotFound: {s}", .{name});
}

fn CmdDef(comptime T: type) type {
    return struct {
        const Fn = fn (T, Context) anyerror!void;
        name: [:0]const u8,
        f: *const Fn,
        meta: Metadata,
    };
}

fn getTargetType(comptime Namespace: type) type {
    return @field(Namespace, "Target");
}

fn getCommands(comptime Namespace: type) []const CmdDef(*getTargetType(Namespace)) {
    @setEvalBranchQuota(10_000);
    comptime switch (@typeInfo(Namespace)) {
        .@"struct" => |info| {
            var count = 0;
            const Target = getTargetType(Namespace);
            // @compileLog(Namespace, Target);
            for (info.decl_names) |decl| {
                // @compileLog(decl, @TypeOf(@field(Namespace, decl)));
                if (@TypeOf(@field(Namespace, decl)) == CmdDef(*Target).Fn)
                    count += 1;
            }
            var cmds: [count]CmdDef(*Target) = undefined;
            var i = 0;
            for (info.decl_names) |decl| {
                if (@TypeOf(@field(Namespace, decl)) == CmdDef(*Target).Fn) {
                    cmds[i] = .{
                        .f = &@field(Namespace, decl),
                        .name = decl,
                        .meta = if (@hasDecl(Namespace, decl ++ "_meta"))
                            @field(Namespace, decl ++ "_meta")
                        else
                            @compileError(decl ++ " has no meta"),
                    };
                    i += 1;
                }
            }
            const cmds_const = cmds;
            return &cmds_const;
        },
        else => @compileError("expected tuple or struct type"),
    };
}

pub fn Collection(comptime Namespace: type) type {
    const cmds = comptime getCommands(Namespace);
    const Target = getTargetType(Namespace);
    const Clsr = Closure(*Target);
    var field_names: [cmds.len][]const u8 = undefined;
    var field_types: [cmds.len]type = undefined;
    var field_attrs: [cmds.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    inline for (cmds, 0..) |cmd, i| {
        @setEvalBranchQuota(10_000);
        field_names[i] = cmd.name;
        field_types[i] = Clsr;
        field_attrs[i] = .{
            .@"comptime" = false,
            .@"align" = if (@sizeOf(Clsr) > 0) @alignOf(Clsr) else 0,
            .default_value_ptr = null,
        };
    }
    const Fields = @Struct(.auto, null, &field_names, &field_types, &field_attrs);
    return struct {
        fields: Fields,

        const Self = @This();

        pub fn init(self: *Self, targetPtr: *Target) !void {
            if (cmds.len == 0)
                @compileError("no commands found in type " ++ @typeName(Target) ++ " (did you mark them public?)");
            inline for (cmds) |cmd|
                @field(self.fields, cmd.name) = Closure(*Target).init(cmd.f, targetPtr, cmd.name, cmd.meta);
            try self.register();
        }

        pub fn init_unregistered(self: *Self, targetPtr: *Target) void {
            if (cmds.len == 0)
                @compileError("no commands found in type " ++ @typeName(Target) ++ " (did you mark them public?)");
            inline for (cmds) |cmd| {
                @field(self.fields, cmd.name) = Closure(*Target).init(cmd.f, targetPtr, cmd.name, cmd.meta);
            }
        }

        pub fn deinit(self: *Self) void {
            self.unregister();
        }

        pub fn register(self: *Self) !void {
            inline for (cmds) |cmd|
                try @field(self.fields, cmd.name).register();
        }

        pub fn unregister(self: *Self) void {
            inline for (cmds) |cmd|
                Closure(*Target).unregister(&@field(self.fields, cmd.name));
        }
    };
}
