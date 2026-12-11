const std = @import("std");
const tp = @import("thespian");
const root = @import("root");
const command = @import("command");
const SessionContext = @import("SessionContext");

const Vt = @import("Vt.zig");
const Terminal = @import("Terminal");
const TerminalOnExit = @import("config").TerminalOnExit;

const State = struct {
    vts: std.ArrayList(*Vt) = .empty,
    most_recent: ?*Vt = null,
    next_id: u64 = 1,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.vts.deinit(allocator);
    }
};

fn state() *State {
    return SessionContext.current().state(State);
}

pub fn set_most_recent(vt: *Vt) void {
    state().most_recent = vt;
}

pub fn any_terminals() bool {
    for (state().vts.items) |_| return true;
    return false;
}

pub fn any_busy_terminals() bool {
    for (state().vts.items) |vt| if (vt.is_busy()) return true;
    return false;
}

pub fn snapshot_alt_screens() void {
    for (state().vts.items) |vt| vt.snapshot_alt_screen();
}

pub fn all() []const *Vt {
    return state().vts.items;
}

pub fn most_recent_index() ?usize {
    return index_of(state().most_recent);
}

pub fn create(env: std.process.Environ.Map, on_exit: TerminalOnExit) !*Vt {
    const allocator = root.get_init().gpa;
    const self = try allocator.create(Vt);
    errdefer allocator.destroy(self);
    self.* = .{
        .id = state().next_id,
        .vt = undefined,
        .env = env,
        .write_buf = undefined, // managed via self.vt's pty_writer pointer
        .pty_pid = null,
        .on_exit = on_exit,
    };
    try state().vts.append(SessionContext.current().allocator, self);
    state().next_id += 1;
    return self;
}

pub fn destroyed(gone: *Vt) void {
    const allocator = root.get_init().gpa;
    if (state().most_recent == gone) state().most_recent = null;
    for (state().vts.items, 0..) |vt, i| if (vt == gone) {
        _ = state().vts.orderedRemove(i);
        break;
    };
    allocator.destroy(gone);
    tp.self_pid().send(.{ "vt", "gone" }) catch {};
}

pub fn run(io: std.Io, allocator: std.mem.Allocator, ctx: command.Context, rows: u16, cols: u16) !*Vt {
    if (state().most_recent) |mr| if (index_of(mr) != null and can_reuse(mr, ctx)) switch (try mr.run_cmd(ctx)) {
        .ok => return set_most_recent_and(mr),
        .busy => {},
    };
    for (state().vts.items) |vt| {
        if (vt == state().most_recent) continue; // already tried above
        if (!can_reuse(vt, ctx)) continue;
        switch (try vt.run_cmd(ctx)) {
            .ok => return set_most_recent_and(vt),
            .busy => continue,
        }
    }
    return set_most_recent_and(try Vt.run_new_cmd(io, allocator, ctx, rows, cols));
}

fn can_reuse(vt: *const Vt, ctx: command.Context) bool {
    return vt.process_exited and vt.is_last_cmd(ctx.args.buf);
}

fn set_most_recent_and(vt: *Vt) *Vt {
    state().most_recent = vt;
    return vt;
}

pub fn shutdown_all() void {
    while (state().vts.items.len > 0) {
        const vt = state().vts.items[state().vts.items.len - 1];
        vt.deinit(vt.vt.allocator);
    }
    state().vts.clearAndFree(SessionContext.current().allocator);
    state().most_recent = null;
}

pub fn set_frame_time(frame_time_us: u64) void {
    for (state().vts.items) |vt| vt.set_frame_time(frame_time_us);
}

pub fn receive_event(from: tp.pid_ref, m: tp.message) !void {
    var event: Vt.Event = undefined;
    if (!(m.match(.{ "VT", tp.extract(&event) }) catch false)) return;

    for (state().vts.items) |vt| {
        if (vt.pty_pid) |pty_pid| if (pty_pid.instance_id() == from.instance_id()) {
            try vt.process_event(event);
            return;
        };
    }
}

pub fn position(target: *const Vt) ?struct { index: usize, count: usize } {
    for (state().vts.items, 0..) |vt, i| if (vt == target)
        return .{ .index = i + 1, .count = state().vts.items.len };
    return null;
}

pub fn running_except(exclude: *const Vt) ?*Vt {
    for (state().vts.items) |vt| if (vt != exclude and !vt.process_exited) return vt;
    return null;
}

pub fn index_of(target: ?*const Vt) ?usize {
    const t = target orelse return null;
    for (state().vts.items, 0..) |vt, i| if (vt == t) return i;
    return null;
}

pub fn by_id(id: u64) ?*Vt {
    for (state().vts.items) |vt| if (vt.id == id) return vt;
    return null;
}

pub fn by_index(idx: usize) ?*Vt {
    for (state().vts.items, 0..) |vt, i| if (i == idx) return vt;
    return null;
}

pub fn next(current: ?*const Vt) ?*Vt {
    if (state().vts.items.len == 0) return null;
    const i = index_of(current) orelse return state().vts.items[0];
    return state().vts.items[(i + 1) % state().vts.items.len];
}

pub fn prev(current: ?*const Vt) ?*Vt {
    if (state().vts.items.len == 0) return null;
    const i = index_of(current) orelse return state().vts.items[state().vts.items.len - 1];
    return state().vts.items[(i + state().vts.items.len - 1) % state().vts.items.len];
}

pub fn reap_ref(ref: usize) void {
    for (state().vts.items) |vt| if (@intFromPtr(vt) == ref) {
        if (vt.process_exited) vt.deinit(vt.vt.allocator);
        return;
    };
}

pub fn end_osc52_read(id: u64) void {
    for (state().vts.items) |vt| if (vt.id == id) {
        if (!vt.process_exited) vt.vt.endOsc52Read();
        return;
    };
}

pub fn respond_osc52_paste(id: u64, selection: Terminal.Selection, text: []const u8) void {
    for (state().vts.items) |vt| if (vt.id == id) {
        if (!vt.process_exited) vt.vt.respondOsc52Paste(selection, text);
        return;
    };
}

pub fn reap_exited(keep: ?*const Vt) void {
    var i: usize = 0;
    while (i < state().vts.items.len) {
        const vt = state().vts.items[i];
        if (vt.process_exited and vt != keep) {
            // deinit calls back into destroyed(), which removes vt at index i,
            // shifting the next entry into i, so we do not advance here.
            vt.deinit(vt.vt.allocator);
        } else i += 1;
    }
}
