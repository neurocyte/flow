const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const EventHandler = @import("EventHandler");
const get_now = @import("soft_root").root.get_now;
const FileStore = @import("FileStore");
const EditSet = @import("EditSet");
const Buffer = @import("Buffer.zig");

const Self = @This();

allocator: std.mem.Allocator,
buffers: std.StringHashMapUnmanaged(*Buffer),
file_store: ?FileStore = null,
edit_set_applier: ?EditSetApplier = null,
watched: std.AutoHashMapUnmanaged(*Buffer, []const u8) = .empty,
next_request_id: usize = 1,
saves: std.AutoHashMapUnmanaged(usize, PendingSave) = .empty,
save_groups: std.AutoHashMapUnmanaged(usize, SaveGroup) = .empty,
loads: std.AutoHashMapUnmanaged(usize, PendingLoad) = .empty,
listeners: std.AutoHashMapUnmanaged(*Buffer, std.ArrayList(Listener)) = .empty,
notifying: bool = false,
pending_events: std.ArrayList(PendingEvent) = .empty,
dead: std.ArrayList(*Buffer) = .empty,
reap_pending: bool = false,
shown: std.AutoHashMapUnmanaged(*Buffer, []const u8) = .empty,
shown_hook: ?ShownHook = null,
save_all_hook: ?SaveAllHook = null,

pub const ShownHook = struct {
    ctx: *anyopaque,
    shown: *const fn (ctx: *anyopaque, abs_path: []const u8) void,
    hidden: *const fn (ctx: *anyopaque, abs_path: []const u8) void,
};

pub const SaveAllHook = struct {
    ctx: *anyopaque,
    prepare: *const fn (ctx: *anyopaque, buffer: *Buffer) void,
};

pub const Track = enum { none, full };

pub const Listener = struct {
    id: u64,
    track: Track,
    target: union(enum) {
        process: tp.piid,
        event_handler: EventHandler,
    },

    pub fn send(self: Listener, event: anytype) bool {
        var buf: [tp.max_message_size]u8 = undefined;
        const m: tp.message = if (@TypeOf(event) == tp.message) event else .{ .buf = cbor.fmtBuf(&buf, event) catch return false };
        switch (self.target) {
            .process => |piid| {
                const pid = tp.pid.from_id(piid) orelse return false;
                defer pid.deinit();
                pid.send(.{ "reply", self.id, cbor.Raw{ .bytes = m.buf } }) catch return false;
            },
            .event_handler => |handler| handler.send(tp.self_pid(), m) catch |e|
                log.err("listener {d} failed: {t}", .{ self.id, e }),
        }
        return true;
    }

    fn eql(self: Listener, other: Listener) bool {
        if (self.id != other.id) return false;
        return switch (self.target) {
            .process => |piid| switch (other.target) {
                .process => |other_piid| piid == other_piid,
                .event_handler => false,
            },
            .event_handler => |handler| switch (other.target) {
                .process => false,
                .event_handler => |other_handler| handler.ptr == other_handler.ptr and handler.vtable == other_handler.vtable,
            },
        };
    }
};

const PendingEvent = struct {
    buffer: *Buffer,
    message: []const u8,
};

pub const LoadError = error{ OutOfMemory, LoadNoFileName };

pub const LoadOptions = struct {
    then: ?cbor.Raw = null,
    on_error: ?cbor.Raw = null,
};

const Reload = struct {
    buffer: Buffer.Ref,
    root: Buffer.Root,
    reason: Reason = .user,
    state: State = .current,

    const Reason = enum { user, external, open, compare, restore };
    const State = enum { current, superseded };
};

const PendingLoad = struct {
    id: usize,
    stream: ?FileStore.ReadStream = null,
    file_path: []const u8,
    abs_path: []const u8,
    thens: std.ArrayList(cbor.Raw) = .empty,
    on_errors: std.ArrayList(cbor.Raw) = .empty,
    reload: ?Reload = null,
    retried: bool = false,
    started: std.Io.Timestamp,

    fn deinit(self: *PendingLoad, allocator: std.mem.Allocator) void {
        if (self.stream) |*stream| stream.deinit();
        allocator.free(self.file_path);
        allocator.free(self.abs_path);
        for (self.thens.items) |then| allocator.free(then.bytes);
        self.thens.deinit(allocator);
        for (self.on_errors.items) |on_error| allocator.free(on_error.bytes);
        self.on_errors.deinit(allocator);
    }
};

pub const SaveError = error{ OutOfMemory, FileStoreNotReady, FileStoreSendFailed, SaveNoFileName, FileChangedOnDisk };

pub const Overwrite = enum { check, force };

pub const SaveOptions = struct {
    auto_save: bool = false,
    overwrite: Overwrite = .check,
    then: ?cbor.Raw = null,
};

pub const SaveAllOptions = struct {
    then: ?cbor.Raw = null,
    then_on_error: bool = false,
};

const PendingSave = struct {
    stream: FileStore.WriteStream,
    buffer: Buffer.Ref,
    root: Buffer.Root,
    eol_mode: Buffer.EolMode,
    file_path: []const u8,
    auto_save: bool,
    then: ?cbor.Raw,
    group: ?usize,
    started: std.Io.Timestamp,
    prepare_us: i64,
    start_us: i64,
    bytes: usize,
    disk_hash: EditSet.Hash,

    fn deinit(self: *PendingSave, allocator: std.mem.Allocator) void {
        self.stream.deinit();
        allocator.free(self.file_path);
        if (self.then) |then| allocator.free(then.bytes);
    }
};

const SaveGroup = struct {
    remaining: usize = 0,
    failed: bool = false,
    then: ?cbor.Raw,
    then_on_error: bool,
};

pub fn init(allocator: std.mem.Allocator) Self {
    return .{
        .allocator = allocator,
        .buffers = .{},
    };
}

pub fn deinit(self: *Self) void {
    var i = self.buffers.iterator();
    while (i.next()) |p| {
        self.unshow_buffer(p.value_ptr.*);
        self.unwatch_buffer(p.value_ptr.*);
        self.allocator.free(p.key_ptr.*);
        p.value_ptr.*.deinit();
    }
    self.buffers.deinit(self.allocator);
    for (self.dead.items) |buffer| buffer.deinit();
    self.dead.deinit(self.allocator);
    self.watched.deinit(self.allocator);
    self.shown.deinit(self.allocator);
    var listeners = self.listeners.valueIterator();
    while (listeners.next()) |list| list.deinit(self.allocator);
    self.listeners.deinit(self.allocator);
    for (self.pending_events.items) |event| self.allocator.free(event.message);
    self.pending_events.deinit(self.allocator);
    var saves = self.saves.valueIterator();
    while (saves.next()) |pending| {
        if (self.file_store) |*file_store| pending.stream.abort(file_store);
        pending.deinit(self.allocator);
    }
    self.saves.deinit(self.allocator);
    var groups = self.save_groups.valueIterator();
    while (groups.next()) |group| if (group.then) |then| self.allocator.free(then.bytes);
    self.save_groups.deinit(self.allocator);
    var loads = self.loads.valueIterator();
    while (loads.next()) |pending| {
        if (self.file_store) |*file_store| if (pending.stream) |*stream| stream.cancel(file_store);
        pending.deinit(self.allocator);
    }
    self.loads.deinit(self.allocator);
    if (self.file_store) |*file_store| file_store.deinit();
}

fn get_buffer(self: *const Self, file_path: []const u8) ?*Buffer {
    return self.buffers.get(file_path);
}

fn add_buffer(self: *Self, buffer: *Buffer) error{OutOfMemory}!void {
    try self.buffers.put(self.allocator, try self.allocator.dupe(u8, buffer.get_file_path()), buffer);
}

pub fn add_listener(self: *Self, buffer: *Buffer, listener: Listener) error{OutOfMemory}!void {
    if (listener.track == .none) return;
    const entry = try self.listeners.getOrPut(self.allocator, buffer);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    for (entry.value_ptr.items) |l| if (l.eql(listener)) return;
    try entry.value_ptr.append(self.allocator, listener);
}

pub fn remove_listener(self: *Self, buffer: *Buffer, listener: Listener) void {
    const list = self.listeners.getPtr(buffer) orelse return;
    for (list.items, 0..) |l, i| if (l.eql(listener)) {
        _ = list.orderedRemove(i);
        return;
    };
}

fn is_listener(self: *const Self, buffer: *Buffer, listener: Listener) bool {
    const list = self.listeners.getPtr(buffer) orelse return false;
    for (list.items) |l| if (l.eql(listener)) return true;
    return false;
}

fn notify(self: *Self, buffer: *Buffer, event: []const u8, extra: anytype) void {
    var buf: [tp.max_message_size]u8 = undefined;
    const m = tp.message.fmtbuf(&buf, .{ "buffer", event, buffer.id, buffer.get_file_path() } ++ extra) catch |e| {
        log.err("buffer event {s} dropped: {t}", .{ event, e });
        return;
    };
    if (self.notifying) {
        const message = self.allocator.dupe(u8, m.buf) catch |e| {
            log.err("buffer event {s} dropped: {t}", .{ event, e });
            return;
        };
        self.pending_events.append(self.allocator, .{ .buffer = buffer, .message = message }) catch |e| {
            self.allocator.free(message);
            log.err("buffer event {s} dropped: {t}", .{ event, e });
        };
        return;
    }
    self.notifying = true;
    defer self.notifying = false;
    self.deliver(buffer, m);
    var i: usize = 0;
    while (i < self.pending_events.items.len) : (i += 1) {
        const pending = self.pending_events.items[i];
        defer self.allocator.free(pending.message);
        self.deliver(pending.buffer, .{ .buf = pending.message });
    }
    self.pending_events.clearRetainingCapacity();
}

fn deliver(self: *Self, buffer: *Buffer, m: tp.message) void {
    const live = self.listeners.getPtr(buffer) orelse return;
    var stack_buf: [16]Listener = undefined;
    const heap_buf: ?[]Listener = if (live.items.len > stack_buf.len)
        self.allocator.dupe(Listener, live.items) catch |e| {
            log.err("buffer event dropped: {t}", .{e});
            return;
        }
    else
        null;
    defer if (heap_buf) |listeners| self.allocator.free(listeners);
    const listeners = heap_buf orelse blk: {
        @memcpy(stack_buf[0..live.items.len], live.items);
        break :blk stack_buf[0..live.items.len];
    };
    for (listeners) |listener| {
        if (!self.is_listener(buffer, listener)) continue;
        if (!listener.send(m)) self.remove_listener(buffer, listener);
    }
}

fn remove_listeners(self: *Self, buffer: *Buffer) void {
    var kv = self.listeners.fetchRemove(buffer) orelse return;
    kv.value.deinit(self.allocator);
}

pub fn delete_buffer(self: *Self, buffer: *Buffer) void {
    self.dead.ensureUnusedCapacity(self.allocator, 1) catch |e| {
        log.err("delete {s} failed: {t}", .{ buffer.get_file_path(), e });
        return;
    };
    const key = self.buffer_key(buffer) orelse return;
    _ = self.buffers.remove(key);
    self.allocator.free(key);
    self.unwatch_buffer(buffer);
    self.unshow_buffer(buffer);
    self.notify(buffer, "deleted", .{});
    self.dead.appendAssumeCapacity(buffer);
    if (self.reap_pending) return;
    tp.self_pid().send(.{ "buffer_manager", "reap" }) catch |e| {
        log.err("buffer reap request failed: {t}", .{e});
        return;
    };
    self.reap_pending = true;
}

fn buffer_key(self: *const Self, buffer: *Buffer) ?[]const u8 {
    var i = self.buffers.iterator();
    while (i.next()) |p| if (p.value_ptr.* == buffer) return p.key_ptr.*;
    return null;
}

pub fn reap(self: *Self) void {
    self.reap_pending = false;
    for (self.dead.items) |buffer| {
        self.remove_listeners(buffer);
        buffer.deinit();
    }
    self.dead.clearRetainingCapacity();
}

pub fn open_file(self: *Self, file_path: []const u8, now: std.Io.Timestamp) error{BufferNotLoaded}!*Buffer {
    const buffer = self.get_buffer(file_path) orelse return error.BufferNotLoaded;
    buffer.update_last_used_time(now);
    if (buffer.hidden) self.notify(buffer, "shown", .{});
    buffer.hidden = false;
    self.update_shown(buffer);
    return buffer;
}

pub fn needs_load(self: *const Self, file_path: []const u8) bool {
    const buffer = self.get_buffer(file_path) orelse return true;
    return !buffer.is_ephemeral() and buffer.hidden and !buffer.is_dirty() and buffer.file_state != .deleted_on_disk;
}

pub fn load(self: *Self, file_path: []const u8, options: LoadOptions) LoadError!void {
    const then: ?cbor.Raw = if (options.then) |t| .{ .bytes = try self.allocator.dupe(u8, t.bytes) } else null;
    errdefer if (then) |t| self.allocator.free(t.bytes);
    const on_error: ?cbor.Raw = if (options.on_error) |t| .{ .bytes = try self.allocator.dupe(u8, t.bytes) } else null;
    errdefer if (on_error) |t| self.allocator.free(t.bytes);
    const pending = if (self.get_buffer(file_path)) |buffer| blk: {
        const pending = self.find_reload(buffer.to_ref()) orelse
            break :blk try self.add_load(file_path, .{ .buffer = buffer.to_ref(), .root = buffer.root, .reason = .open });
        switch (pending.reload.?.reason) {
            .compare, .restore => pending.reload.?.reason = .open,
            .user, .external, .open => {},
        }
        break :blk pending;
    } else self.find_load(file_path) orelse try self.add_load(file_path, null);
    try pending.thens.ensureUnusedCapacity(self.allocator, 1);
    try pending.on_errors.ensureUnusedCapacity(self.allocator, 1);
    if (then) |t| pending.thens.appendAssumeCapacity(t);
    if (on_error) |t| pending.on_errors.appendAssumeCapacity(t);
    if (pending.stream == null) self.start_load_stream(pending);
}

pub fn reload(self: *Self, buffer: *Buffer, reason: Reload.Reason) LoadError!void {
    if (buffer.is_ephemeral()) return;
    const pending = try self.add_load(buffer.get_file_path(), .{
        .buffer = buffer.to_ref(),
        .root = buffer.root,
        .reason = reason,
    });
    self.start_load_stream(pending);
}

pub fn reload_if_changed_on_disk(self: *Self, buffer: *Buffer) LoadError!void {
    if (!buffer.hidden or buffer.file_state != .changed_on_disk or buffer.is_dirty()) return;
    if (self.find_reload(buffer.to_ref()) != null) return;
    try self.reload(buffer, .external);
}

fn find_reload(self: *Self, buffer: Buffer.Ref) ?*PendingLoad {
    var it = self.loads.valueIterator();
    while (it.next()) |pending|
        if (pending.reload) |reload_of| if (reload_of.buffer == buffer) return pending;
    return null;
}

fn find_load(self: *Self, file_path: []const u8) ?*PendingLoad {
    var it = self.loads.valueIterator();
    while (it.next()) |pending|
        if (pending.reload == null and std.mem.eql(u8, pending.file_path, file_path)) return pending;
    return null;
}

fn add_load(self: *Self, file_path: []const u8, reload_of: @FieldType(PendingLoad, "reload")) LoadError!*PendingLoad {
    const abs_path = try self.resolve_path(file_path) orelse return error.LoadNoFileName;
    errdefer self.allocator.free(abs_path);
    const owned_path = try self.allocator.dupe(u8, file_path);
    errdefer self.allocator.free(owned_path);
    const id = self.new_request_id();
    try self.loads.put(self.allocator, id, .{
        .id = id,
        .file_path = owned_path,
        .abs_path = abs_path,
        .reload = reload_of,
        .started = get_now(),
    });
    return self.loads.getPtr(id).?;
}

pub const EditSetApplier = struct {
    ctx: *anyopaque,
    apply: *const fn (ctx: *anyopaque, buffer: *Buffer, edit_set: []const u8, now: std.Io.Timestamp) anyerror!void,
    reloaded: *const fn (ctx: *anyopaque, buffer: *Buffer) void,
};

fn start_stream(self: *Self, file_store: *const FileStore, pending: *PendingLoad) FileStore.Error!FileStore.ReadStream {
    if (self.edit_set_applier) |_| if (pending.reload) |reload_of| if (self.buffer_from_ref(reload_of.buffer)) |buffer|
        if (buffer.root == reload_of.root)
            return .start_diff(file_store, self.allocator, pending.id, pending.abs_path, buffer.store_to_string_cached(buffer.root, .lf), .{});
    return .start(file_store, self.allocator, pending.id, pending.abs_path, .{});
}

fn start_load_stream(self: *Self, pending: *PendingLoad) void {
    const file_store = self.file_store orelse return; // started by set_file_store
    pending.stream = self.start_stream(&file_store, pending) catch |e| {
        log.err("open {s} failed: {t}", .{ pending.file_path, e });
        _ = self.finish_load(pending.id, false);
        return;
    };
}

pub const LoadResult = enum { nochange, modified, reloaded, changed_on_disk };

fn load_progress(self: *Self, id: usize, m: tp.message) LoadResult {
    const pending = self.loads.getPtr(id) orelse return .nochange;
    const file_store = self.file_store orelse return .nochange;
    const stream = if (pending.stream) |*stream| stream else return .nochange;
    const result = stream.receive(&file_store, m) catch |e| {
        if (e == error.FileStoreStreamFailed and !pending.retried and
            std.mem.eql(u8, stream.error_name, "FileChangedDuringRead"))
        {
            pending.retried = true;
            stream.deinit();
            pending.stream = null;
            self.start_load_stream(pending);
            return .nochange;
        }
        log.err("open {s} failed: {s}", .{
            pending.file_path,
            if (e == error.FileStoreStreamFailed) stream.error_name else @errorName(e),
        });
        _ = self.finish_load(id, false);
        return .nochange;
    };
    if (result == .pending) return .nochange;
    const reason = self.finish_load(id, true) orelse return .modified;
    return switch (reason) {
        .compare, .restore => .modified,
        .user, .external, .open => .reloaded,
    };
}

fn finish_load(self: *Self, id: usize, ok: bool) ?Reload.Reason {
    var kv = self.loads.fetchRemove(id) orelse return null;
    defer kv.value.deinit(self.allocator);
    const pending = &kv.value;
    self.complete_load(pending, ok) catch
        for (pending.on_errors.items) |on_error| tp.self_pid().send_raw(.{ .buf = on_error.bytes }) catch {};
    const reload_of = pending.reload orelse return null;
    if (reload_of.state == .superseded)
        if (self.buffer_from_ref(reload_of.buffer)) |buffer|
            self.reload(buffer, if (buffer.is_dirty()) .compare else .external) catch {};
    return reload_of.reason;
}

fn complete_load(self: *Self, pending: *PendingLoad, ok: bool) error{LoadFailed}!void {
    if (!ok) return error.LoadFailed;
    const stream = if (pending.stream) |*stream| stream else return error.LoadFailed;
    const stream_us = pending.started.durationTo(get_now()).toMicroseconds();
    if (stream.edit_set) |edit_set| {
        try self.apply_reload_edit_set(pending, edit_set, stream.eol);
        perf_log.debug("reload {s} total {d:.3}ms edit set {d} [stream {d:.3}]", .{
            pending.file_path,
            to_ms(pending.started.durationTo(get_now()).toMicroseconds()),
            edit_set.len,
            to_ms(stream_us),
        });
        for (pending.thens.items) |then| tp.self_pid().send_raw(.{ .buf = then.bytes }) catch {};
        return;
    }
    const bytes = stream.take_content() catch |e| {
        log.err("open {s} failed: {t}", .{ pending.file_path, e });
        return error.LoadFailed;
    };
    const size = bytes.len;
    const buffer = self.apply_load(pending, bytes, stream.exists) catch |e| {
        log.err("open {s} failed: {t}", .{ pending.file_path, e });
        return error.LoadFailed;
    };
    if (buffer == null) return;
    const total_us = pending.started.durationTo(get_now()).toMicroseconds();
    perf_log.debug("{s} {s} total {d:.3}ms bytes {d} [stream {d:.3} load {d:.3}]", .{
        if (pending.reload != null) "reload" else "open",
        pending.file_path,
        to_ms(total_us),
        size,
        to_ms(stream_us),
        to_ms(total_us - stream_us),
    });
    for (pending.thens.items) |then| tp.self_pid().send_raw(.{ .buf = then.bytes }) catch {};
}

fn apply_reload_edit_set(self: *Self, pending: *PendingLoad, edit_set: []const u8, eol: FileStore.Eol) error{LoadFailed}!void {
    const now: std.Io.Timestamp = get_now();
    const reload_of = if (pending.reload) |*reload_of| reload_of else return error.LoadFailed;
    const applier = self.edit_set_applier orelse return error.LoadFailed;
    const buffer = self.buffer_from_ref(reload_of.buffer) orelse return;
    const eol_mode: Buffer.EolMode = switch (eol) {
        .lf => .lf,
        .crlf => .crlf,
    };
    if (reload_of.reason == .restore) {
        const same = EditSet.is_empty(.{ .bytes = edit_set }) and eol_mode == buffer.file_eol_mode;
        reload_of.reason = self.restored_change(buffer, reload_of.*, same, result_hash(edit_set)) orelse return;
    }
    if (reload_of.reason == .compare)
        return self.compare_done(buffer, reload_of.*, EditSet.is_empty(.{ .bytes = edit_set }) and eol_mode == buffer.file_eol_mode, result_hash(edit_set));
    if (reload_of.reason == .open) buffer.hidden = false;
    self.update_shown(buffer);
    if (buffer.root != reload_of.root)
        return log.warn("reload {s} dropped: the buffer changed while reloading", .{pending.file_path});
    if (!EditSet.is_empty(.{ .bytes = edit_set })) {
        applier.apply(applier.ctx, buffer, edit_set, now) catch |e| switch (e) {
            error.BaseMismatch => return log.warn("reload {s} dropped: the buffer changed while reloading", .{pending.file_path}),
            else => {
                log.err("reload {s} failed: {t}", .{ pending.file_path, e });
                return error.LoadFailed;
            },
        };
        buffer.redetect_indent_size();
    }
    applier.reloaded(applier.ctx, buffer);
    buffer.reloaded(eol_mode, result_hash(edit_set), now);
    buffer.update_last_used_time(now);
    self.notify(buffer, "reloaded", .{});
    if (reload_of.reason == .external)
        log.info("reloaded {s} from disk", .{pending.file_path});
}

fn result_hash(edit_set: []const u8) ?EditSet.Hash {
    const iter = EditSet.Iterator.init(.{ .bytes = edit_set }) catch return null;
    return iter.tail.result_hash;
}

fn restored_change(_: *Self, buffer: *Buffer, reload_of: Reload, same: bool, disk_hash: ?EditSet.Hash) ?Reload.Reason {
    if (reload_of.state == .superseded) return null; // finish_load reloads again
    const hash = disk_hash orelse return null; // check_file_exists reports a missing file
    if (buffer.disk_hash) |stored| {
        if (stored == hash) return null;
    } else if (same) {
        buffer.disk_hash = hash;
        return null;
    } else if (buffer.is_dirty()) return null; // an old session has no hash to compare with
    buffer.file_state = .changed_on_disk;
    if (buffer.is_dirty()) {
        log.warn("{s} changed on disk; reload_file to discard your edits or force_save_file to overwrite", .{buffer.get_file_path()});
        return null;
    }
    if (buffer.hidden) return null;
    return .external;
}

fn compare_done(_: *Self, buffer: *Buffer, reload_of: Reload, same: bool, disk_hash: ?EditSet.Hash) void {
    if (reload_of.state == .superseded) return; // finish_load compares again
    if (same and buffer.root == reload_of.root) {
        buffer.reloaded(buffer.file_eol_mode, disk_hash, get_now());
        log.info("{s} matches the file on disk", .{buffer.get_file_path()});
        return;
    }
    buffer.file_state = .changed_on_disk;
    log.warn("{s} changed on disk; reload_file to discard your edits or force_save_file to overwrite", .{buffer.get_file_path()});
}

fn apply_load(self: *Self, pending: *PendingLoad, bytes: []u8, exists: bool) !?*Buffer {
    const now: std.Io.Timestamp = get_now();
    if (pending.reload) |*reload_of| {
        const buffer = self.buffer_from_ref(reload_of.buffer) orelse {
            self.allocator.free(bytes);
            return null;
        };
        if (reload_of.reason == .restore) {
            const same = exists and std.mem.eql(u8, bytes, buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode));
            reload_of.reason = self.restored_change(buffer, reload_of.*, same, if (exists) EditSet.hash(bytes) else null) orelse {
                self.allocator.free(bytes);
                return null;
            };
        }
        if (reload_of.reason == .compare) {
            defer self.allocator.free(bytes);
            self.compare_done(buffer, reload_of.*, exists and buffer.root == reload_of.root and
                std.mem.eql(u8, bytes, buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode)), if (exists) EditSet.hash(bytes) else null);
            return null;
        }
        if (reload_of.reason == .open) buffer.hidden = false;
        self.update_shown(buffer);
        if (buffer.root != reload_of.root) {
            log.warn("reload {s} dropped: the buffer changed while reloading", .{pending.file_path});
            self.allocator.free(bytes);
            return if (reload_of.reason == .open) buffer else null;
        }
        buffer.store_undo(&[_]u8{}) catch {};
        try buffer.load_from_owned_bytes_and_update(buffer.get_file_path(), bytes, exists, now);
        buffer.update_last_used_time(now);
        if (reload_of.reason == .external)
            log.info("reloaded {s} from disk", .{pending.file_path});
        return buffer;
    }
    if (self.get_buffer(pending.file_path)) |buffer| {
        try buffer.load_from_owned_bytes_and_update(pending.file_path, bytes, exists, now);
        buffer.hidden = false;
        self.update_shown(buffer);
        return buffer;
    }
    var buffer = try Buffer.create(self.allocator, now);
    errdefer buffer.deinit();
    try buffer.load_from_owned_bytes_and_update(pending.file_path, bytes, exists, now);
    try self.add_buffer(buffer);
    self.watch_buffer(buffer);
    self.update_shown(buffer);
    return buffer;
}

fn start_queued_loads(self: *Self) void {
    var ids: std.ArrayList(usize) = .empty;
    defer ids.deinit(self.allocator);
    var it = self.loads.valueIterator();
    while (it.next()) |pending| if (pending.stream == null)
        ids.append(self.allocator, pending.id) catch {};
    for (ids.items) |id| if (self.loads.getPtr(id)) |pending| self.start_load_stream(pending);
}

pub fn open_scratch(self: *Self, file_path: []const u8, content: []const u8, now: std.Io.Timestamp) Buffer.LoadError!*Buffer {
    const buffer = if (self.buffers.get(file_path)) |buffer| buffer else blk: {
        var buffer = try Buffer.create(self.allocator, now);
        errdefer buffer.deinit();
        try buffer.load_from_string_and_update(file_path, content, now);
        buffer.file_exists = true;
        try self.add_buffer(buffer);
        break :blk buffer;
    };
    buffer.update_last_used_time(now);
    buffer.hidden = false;
    if (buffer.ephemeral == .no) buffer.ephemeral = .generated;
    self.update_shown(buffer);
    return buffer;
}

pub fn create_hidden(self: *Self, file_path: []const u8, now: std.Io.Timestamp) Buffer.LoadError!*Buffer {
    var buffer = try Buffer.create(self.allocator, now);
    errdefer buffer.deinit();
    try buffer.load_from_string_and_update(file_path, "", now);
    buffer.file_exists = true;
    buffer.hidden = true;
    buffer.ephemeral = .generated;
    try self.add_buffer(buffer);
    return buffer;
}

pub fn mark_user_created(_: *Self, buffer: *Buffer) void {
    if (buffer.ephemeral == .generated) buffer.ephemeral = .user_created;
}

pub fn mark_not_ephemeral(self: *Self, buffer: *Buffer) void {
    buffer.mark_not_ephemeral();
    self.watch_buffer(buffer);
    self.update_shown(buffer);
}

pub fn write_state(self: *const Self, writer: *std.Io.Writer) error{ Stop, OutOfMemory, WriteFailed }!void {
    const buffers = self.list_unordered(self.allocator) catch return;
    defer self.allocator.free(buffers);
    try cbor.writeArrayHeader(writer, buffers.len);
    for (buffers) |buffer| {
        tp.trace(tp.channel.debug, .{ @typeName(Self), "write_state", buffer.get_file_path(), buffer.file_type_name });
        buffer.write_state(writer) catch |e| {
            tp.trace(tp.channel.debug, .{ @typeName(Self), "write_state", "failed", e });
            return;
        };
    }
}

pub fn extract_state(self: *Self, iter: *[]const u8, now: std.Io.Timestamp) !void {
    var len = try cbor.decodeArrayHeader(iter);
    tp.trace(tp.channel.debug, .{ @typeName(Self), "extract_state", len });
    while (len > 0) : (len -= 1) {
        var buffer = try Buffer.create(self.allocator, now);
        errdefer buffer.deinit();
        try buffer.extract_state(iter, now);
        try self.add_buffer(buffer);
        self.watch_buffer(buffer);
        self.check_file_exists(buffer);
        self.update_shown(buffer);
        if (buffer.file_exists and !buffer.is_ephemeral())
            self.reload(buffer, .restore) catch |e|
                log.err("restore {s} failed: {t}", .{ buffer.get_file_path(), e });
        tp.trace(tp.channel.debug, .{ "buffer", "extract", buffer.get_file_path(), buffer.file_type_name });
    }
}

pub fn get_buffer_for_file(self: *const Self, file_path: []const u8) ?*Buffer {
    return self.get_buffer(file_path);
}

pub fn rename_buffer(self: *Self, buffer: *Buffer, file_path: []const u8) error{ OutOfMemory, BufferNotFound, BufferExists }!void {
    if (self.buffers.contains(file_path)) return error.BufferExists;
    const new_key = try self.allocator.dupe(u8, file_path);
    errdefer self.allocator.free(new_key);
    try self.buffers.ensureUnusedCapacity(self.allocator, 1);
    const kv = self.buffers.fetchRemove(buffer.get_file_path()) orelse return error.BufferNotFound;
    defer self.allocator.free(kv.key);
    self.unshow_buffer(buffer);
    self.unwatch_buffer(buffer);
    buffer.set_file_path(file_path);
    self.buffers.putAssumeCapacity(new_key, buffer);
    self.watch_buffer(buffer);
    self.update_shown(buffer);
    self.notify(buffer, "renamed", .{kv.key});
}

pub fn retire(_: *Self, buffer: *Buffer, meta: ?[]const u8) void {
    if (meta) |buf| buffer.set_meta(buf) catch {};
    tp.trace(tp.channel.debug, .{ "buffer", "retire", buffer.get_file_path(), "hidden", buffer.hidden, "ephemeral", buffer.ephemeral });
    if (meta) |buf| tp.trace(tp.channel.debug, tp.message{ .buf = buf });
}

pub fn discard_buffer(self: *Self, buffer: *Buffer) void {
    self.notify(buffer, "discarded", .{});
}

pub fn discard_all(self: *Self) void {
    var it = self.listeners.keyIterator();
    while (it.next()) |buffer| self.discard_buffer(buffer.*);
}

pub fn close_buffer(self: *Self, buffer: *Buffer) void {
    buffer.hidden = true;
    buffer.set_last_view(null);
    self.update_shown(buffer);
    self.notify(buffer, "hidden", .{});
    tp.trace(tp.channel.debug, .{ "buffer", "close", buffer.get_file_path(), "hidden", buffer.hidden, "ephemeral", buffer.ephemeral });
    if (buffer.is_ephemeral())
        self.delete_buffer(buffer);
}

pub fn list_most_recently_used(self: *Self, allocator: std.mem.Allocator) error{OutOfMemory}![]*Buffer {
    const result = try self.list_unordered(allocator);

    std.mem.sort(*Buffer, result, {}, struct {
        fn less_fn(_: void, lhs: *Buffer, rhs: *Buffer) bool {
            return lhs.utime > rhs.utime;
        }
    }.less_fn);

    return result;
}

pub fn list_unordered(self: *const Self, allocator: std.mem.Allocator) error{OutOfMemory}![]*Buffer {
    var buffers = try std.ArrayList(*Buffer).initCapacity(allocator, self.buffers.size);
    var i = self.buffers.iterator();
    while (i.next()) |kv|
        (try buffers.addOne(allocator)).* = kv.value_ptr.*;
    return buffers.toOwnedSlice(allocator);
}

pub fn is_dirty(self: *const Self) bool {
    var i = self.buffers.iterator();
    while (i.next()) |kv|
        if (kv.value_ptr.*.is_dirty())
            return true;
    return false;
}

pub fn count_dirty_buffers(self: *const Self) usize {
    var count: usize = 0;
    var i = self.buffers.iterator();

    while (i.next()) |p| {
        const buffer = p.value_ptr.*;
        if (!buffer.is_ephemeral() and buffer.is_dirty()) {
            count += 1;
        }
    }
    return count;
}

pub fn has_any_buffers(self: *const Self) bool {
    var i = self.buffers.iterator();
    if (i.next()) |_| return true;
    return false;
}

pub fn has_any_non_hidden_buffers(self: *const Self) bool {
    var i = self.buffers.iterator();
    if (i.next()) |kv| {
        const buffer = kv.value_ptr.*;
        if (!buffer.hidden) return true;
    }
    return false;
}

pub fn is_buffer_dirty(self: *const Self, file_path: []const u8) bool {
    return if (self.get_buffer(file_path)) |buffer| buffer.is_dirty() else false;
}

pub fn save(self: *Self, buffer: *Buffer, options: SaveOptions) SaveError!void {
    return self.save_in_group(buffer, options, null);
}

pub fn save_all(self: *Self, options: SaveAllOptions) SaveError!void {
    const then: ?cbor.Raw = if (options.then) |t| .{ .bytes = try self.allocator.dupe(u8, t.bytes) } else null;
    errdefer if (then) |t| self.allocator.free(t.bytes);
    const group_id = self.new_request_id();
    try self.save_groups.put(self.allocator, group_id, .{ .remaining = 1, .then = then, .then_on_error = options.then_on_error });

    var dirty: std.ArrayList(*Buffer) = .empty;
    defer dirty.deinit(self.allocator);
    var i = self.buffers.valueIterator();
    while (i.next()) |b| {
        const buffer = b.*;
        if (buffer.is_ephemeral())
            buffer.mark_clean()
        else if (buffer.is_dirty())
            dirty.append(self.allocator, buffer) catch {
                self.save_groups.getPtr(group_id).?.failed = true;
            };
    }
    for (dirty.items) |buffer| {
        if (self.save_all_hook) |hook| hook.prepare(hook.ctx, buffer);
        self.save_in_group(buffer, .{ .auto_save = buffer.is_auto_save() }, group_id) catch |e| {
            log.err("save {s} failed: {t}", .{ buffer.get_file_path(), e });
            self.save_groups.getPtr(group_id).?.failed = true;
        };
    }
    self.finish_group_member(group_id, true);
}

pub fn new_request_id(self: *Self) usize {
    defer self.next_request_id += 1;
    return self.next_request_id;
}

fn save_in_group(self: *Self, buffer: *Buffer, options: SaveOptions, group: ?usize) SaveError!void {
    if (options.overwrite == .check and buffer.file_state == .changed_on_disk)
        return error.FileChangedOnDisk;
    const file_store = self.file_store orelse return error.FileStoreNotReady;
    const started: std.Io.Timestamp = get_now();
    const abs_path = try self.resolve_abs_path(buffer) orelse return error.SaveNoFileName;
    defer self.allocator.free(abs_path);

    const root = buffer.root;
    const eol_mode = buffer.file_eol_mode;
    const content = buffer.store_to_string_cached(root, eol_mode);
    const disk_hash = buffer.content_hash();
    const expect: FileStore.Expect = switch (options.overwrite) {
        .force => .any,
        .check => self.expected_on_disk(buffer),
    };
    const prepare_us = started.durationTo(get_now()).toMicroseconds();

    const file_path = try self.allocator.dupe(u8, buffer.get_file_path());
    errdefer self.allocator.free(file_path);
    const then: ?cbor.Raw = if (options.then) |t| .{ .bytes = try self.allocator.dupe(u8, t.bytes) } else null;
    errdefer if (then) |t| self.allocator.free(t.bytes);

    const id = self.new_request_id();
    const stream_started: std.Io.Timestamp = get_now();
    var stream = try FileStore.WriteStream.start(&file_store, self.allocator, id, abs_path, content, .{ .retain_symlinks = Buffer.retain_symlinks, .expect = expect });
    const start_us = stream_started.durationTo(get_now()).toMicroseconds();
    errdefer {
        stream.abort(&file_store);
        stream.deinit();
    }

    // overlapped buffer save replaces
    var effective_group = group;
    if (self.abort_save_for(buffer.to_ref())) |aborted_group| {
        if (group == null)
            effective_group = aborted_group
        else
            self.finish_group_member(aborted_group, false);
    }
    try self.saves.put(self.allocator, id, .{
        .stream = stream,
        .buffer = buffer.to_ref(),
        .root = root,
        .eol_mode = eol_mode,
        .file_path = file_path,
        .auto_save = options.auto_save,
        .then = then,
        .group = effective_group,
        .started = started,
        .prepare_us = prepare_us,
        .start_us = start_us,
        .bytes = content.len,
        .disk_hash = disk_hash,
    });
    if (group) |g| if (self.save_groups.getPtr(g)) |save_group| {
        save_group.remaining += 1;
    };
}

fn expected_on_disk(self: *Self, buffer: *Buffer) FileStore.Expect {
    var it = self.saves.valueIterator();
    while (it.next()) |pending|
        if (pending.buffer == buffer.to_ref() and pending.stream.committed)
            return .{ .hash = pending.disk_hash };
    if (!buffer.file_exists) return .absent;
    return if (buffer.disk_hash) |hash| .{ .hash = hash } else .any;
}

fn abort_save_for(self: *Self, buffer: Buffer.Ref) ?usize {
    var it = self.saves.iterator();
    while (it.next()) |p| {
        if (p.value_ptr.buffer != buffer) continue;
        const id = p.key_ptr.*;
        var kv = self.saves.fetchRemove(id).?;
        const group = kv.value.group;
        if (self.file_store) |*file_store| kv.value.stream.abort(file_store);
        kv.value.deinit(self.allocator);
        return group;
    }
    return null;
}

fn save_progress(self: *Self, id: usize, m: tp.message) void {
    const pending = self.saves.getPtr(id) orelse return;
    const file_store = self.file_store orelse return;
    const result = pending.stream.receive(&file_store, m) catch |e| {
        if (e == error.FileStoreStreamFailed and std.mem.eql(u8, pending.stream.error_name, "FileChangedOnDisk")) {
            if (self.buffer_from_ref(pending.buffer)) |buffer| self.save_conflict(buffer);
            return self.finish_save(id, false);
        }
        log.err("save {s} failed: {s}", .{
            pending.file_path,
            if (e == error.FileStoreStreamFailed) pending.stream.error_name else @errorName(e),
        });
        return self.finish_save(id, false);
    };
    if (result == .done) self.finish_save(id, true);
}

fn save_conflict(self: *Self, buffer: *Buffer) void {
    buffer.file_state = .changed_on_disk;
    if (self.find_reload(buffer.to_ref()) != null) return;
    self.reload(buffer, .compare) catch |e|
        log.err("compare {s} failed: {t}", .{ buffer.get_file_path(), e });
}

fn finish_save(self: *Self, id: usize, ok: bool) void {
    var kv = self.saves.fetchRemove(id) orelse return;
    defer kv.value.deinit(self.allocator);
    const pending = &kv.value;
    if (ok) {
        if (self.buffer_from_ref(pending.buffer)) |buffer| {
            buffer.mark_saved(pending.root, pending.eol_mode, pending.disk_hash);
            self.notify(buffer, "saved", .{});
            tp.self_pid().send(.{ "cmd", "buffer_saved", .{ pending.file_path, pending.auto_save } }) catch {};
        }
        const total_us = pending.started.durationTo(get_now()).toMicroseconds();
        perf_log.debug("save {s} total {d:.3}ms bytes {d} [prepare {d:.3} start {d:.3} wait {d:.3}]", .{
            pending.file_path,
            to_ms(total_us),
            pending.bytes,
            to_ms(pending.prepare_us),
            to_ms(pending.start_us),
            to_ms(total_us - pending.prepare_us - pending.start_us),
        });
        if (pending.then) |then| tp.self_pid().send_raw(.{ .buf = then.bytes }) catch {};
    }
    if (pending.group) |group| self.finish_group_member(group, ok);
}

fn finish_group_member(self: *Self, group_id: usize, ok: bool) void {
    const group = self.save_groups.getPtr(group_id) orelse return;
    if (!ok) group.failed = true;
    group.remaining -|= 1;
    if (group.remaining > 0) return;
    const kv = self.save_groups.fetchRemove(group_id) orelse return;
    const then = kv.value.then orelse return;
    defer self.allocator.free(then.bytes);
    if (!kv.value.failed or kv.value.then_on_error)
        tp.self_pid().send_raw(.{ .buf = then.bytes }) catch {};
}

fn to_ms(us: i64) f64 {
    return @as(f64, @floatFromInt(us)) / 1000.0;
}

pub const ProbeError = error{ OutOfMemory, FileStoreNotReady, FileStoreSendFailed, ProbeNoFileName };

pub fn probe(self: *Self, id: usize, file_path: []const u8) ProbeError!void {
    const file_store = self.file_store orelse return error.FileStoreNotReady;
    const abs_path = try self.resolve_path(file_path) orelse return error.ProbeNoFileName;
    defer self.allocator.free(abs_path);
    return file_store.probe(id, abs_path);
}

pub const FileOpError = error{ OutOfMemory, FileStoreNotReady, FileStoreSendFailed, FileOpNoFileName };

pub fn file_op(self: *Self, op: FileStore.FileOp, file_path: []const u8, to_file_path: []const u8, conflict: FileStore.Conflict, scope: FileStore.Scope) FileOpError!usize {
    const file_store = self.file_store orelse return error.FileStoreNotReady;
    const abs_path = try self.resolve_path(file_path) orelse return error.FileOpNoFileName;
    defer self.allocator.free(abs_path);
    const to_abs_path = if (to_file_path.len > 0) try self.resolve_path(to_file_path) orelse return error.FileOpNoFileName else null;
    defer if (to_abs_path) |p| self.allocator.free(p);
    const id = self.new_request_id();
    try file_store.file_op(id, op, abs_path, to_abs_path orelse "", conflict, scope);
    return id;
}

pub fn is_file_store(self: *const Self, pid: tp.pid_ref) bool {
    const file_store = self.file_store orelse return false;
    return file_store.pid.instance_id() == pid.instance_id();
}

pub fn file_store_exited(self: *Self) void {
    var ids: std.ArrayList(usize) = .empty;
    defer ids.deinit(self.allocator);
    var it = self.saves.iterator();
    while (it.next()) |p| {
        log.err("save {s} failed: file store exited", .{p.value_ptr.file_path});
        ids.append(self.allocator, p.key_ptr.*) catch {};
    }
    const file_store = self.file_store;
    self.file_store = null;
    for (ids.items) |id| self.finish_save(id, false);
    var loads = self.loads.valueIterator();
    while (loads.next()) |pending| if (pending.stream) |*stream| {
        stream.deinit();
        pending.stream = null;
    };
    var watched = self.watched.valueIterator();
    while (watched.next()) |path| self.allocator.free(path.*);
    self.watched.clearRetainingCapacity();
    if (file_store) |fs| {
        var owned = fs;
        owned.deinit();
    }
}

pub fn reload_all(self: *Self) LoadError!void {
    var i = self.buffers.valueIterator();
    while (i.next()) |b| {
        const buffer = b.*;
        if (buffer.is_ephemeral())
            buffer.mark_clean()
        else
            try self.reload(buffer, .user);
    }
}

pub fn delete_all(self: *Self) void {
    var i = self.buffers.iterator();
    while (i.next()) |p| {
        self.unwatch_buffer(p.value_ptr.*);
        self.allocator.free(p.key_ptr.*);
        p.value_ptr.*.deinit();
    }
    self.buffers.clearRetainingCapacity();
}

pub fn delete_others(self: *Self, protected: *Buffer) error{OutOfMemory}!void {
    var to_delete = try std.ArrayList(*Buffer).initCapacity(self.allocator, self.buffers.size);
    defer to_delete.deinit(self.allocator);

    var it = self.buffers.iterator();

    while (it.next()) |p| {
        const buffer = p.value_ptr.*;
        if (buffer != protected)
            to_delete.appendAssumeCapacity(buffer);
    }
    for (to_delete.items) |buffer|
        _ = self.delete_buffer(buffer);
}

pub fn close_others(self: *Self, protected: *Buffer) error{OutOfMemory}!usize {
    var remaining: usize = 0;
    var to_delete = try std.ArrayList(*Buffer).initCapacity(self.allocator, self.buffers.size);
    defer to_delete.deinit(self.allocator);

    var it = self.buffers.iterator();
    while (it.next()) |p| {
        const buffer = p.value_ptr.*;
        if (buffer != protected) {
            if (buffer.is_ephemeral() or !buffer.is_dirty()) {
                to_delete.appendAssumeCapacity(buffer);
            } else {
                remaining += 1;
            }
        }
    }
    for (to_delete.items) |buffer|
        self.delete_buffer(buffer);
    return remaining;
}

pub fn list_deleted_on_disk(self: *const Self, allocator: std.mem.Allocator, excluded: *Buffer) error{OutOfMemory}![]*Buffer {
    var result: std.ArrayList(*Buffer) = .empty;
    errdefer result.deinit(allocator);
    var i = self.buffers.valueIterator();
    while (i.next()) |buffer| if (buffer.* != excluded and buffer.*.file_state == .deleted_on_disk)
        try result.append(allocator, buffer.*);
    return result.toOwnedSlice(allocator);
}

pub fn buffer_from_id(self: *const Self, id: Buffer.Id) ?*Buffer {
    var i = self.buffers.valueIterator();
    while (i.next()) |buffer| if (buffer.*.id == id) return buffer.*;
    return null;
}

pub fn buffer_from_ref(self: *Self, buffer_ref: Buffer.Ref) ?*Buffer {
    var i = self.buffers.iterator();
    while (i.next()) |p|
        if (@intFromPtr(p.value_ptr.*) == @backingInt(buffer_ref))
            return p.value_ptr.*;
    tp.trace(tp.channel.debug, .{ "buffer_from_ref", "failed", buffer_ref });
    return null;
}

pub fn set_file_store(self: *Self, file_store: FileStore) void {
    self.unwatch_all();
    if (self.file_store) |*old| old.deinit();
    self.file_store = file_store;
    var i = self.buffers.valueIterator();
    while (i.next()) |buffer| {
        self.watch_buffer(buffer.*);
        self.check_file_exists(buffer.*);
    }
    self.start_queued_loads();
}

pub fn take_file_store(self: *Self) ?FileStore {
    self.unwatch_all();
    const file_store = self.file_store;
    self.file_store = null;
    return file_store;
}

fn resolve_abs_path(self: *Self, buffer: *Buffer) error{OutOfMemory}!?[]const u8 {
    return self.resolve_path(buffer.get_file_path());
}

fn resolve_path(self: *Self, file_path: []const u8) error{OutOfMemory}!?[]const u8 {
    const project = tp.env.get().str("project");
    return if (std.fs.path.isAbsolute(file_path))
        std.fs.path.resolve(self.allocator, &.{file_path}) catch return error.OutOfMemory
    else if (project.len > 0)
        std.fs.path.resolve(self.allocator, &.{ project, file_path }) catch return error.OutOfMemory
    else
        null;
}

fn watch_buffer(self: *Self, buffer: *Buffer) void {
    if (buffer.is_ephemeral()) return;
    const file_store = self.file_store orelse return;
    if (self.watched.contains(buffer)) return;

    const abs_path = (self.resolve_abs_path(buffer) catch return) orelse return;
    self.watched.put(self.allocator, buffer, abs_path) catch {
        self.allocator.free(abs_path);
        return;
    };
    file_store.watch(abs_path) catch |e| std.log.err("file_store.watch: {s} -> {}", .{ abs_path, e });
}

pub fn get_shown_path(self: *const Self, buffer: *Buffer) ?[]const u8 {
    return self.shown.get(buffer);
}

pub fn get_shown_buffer(self: *const Self, abs_path: []const u8) ?*Buffer {
    var i = self.shown.iterator();
    while (i.next()) |p|
        if (std.mem.eql(u8, p.value_ptr.*, abs_path))
            return p.key_ptr.*;
    return null;
}

fn check_file_exists(self: *Self, buffer: *Buffer) void {
    const file_store = self.file_store orelse return;
    const abs_path = self.watched.get(buffer) orelse return;
    file_store.exists(abs_path) catch |e| std.log.err("file_store.exists: {s} -> {}", .{ abs_path, e });
}

fn unwatch_buffer(self: *Self, buffer: *Buffer) void {
    const kv = self.watched.fetchRemove(buffer) orelse return;
    defer self.allocator.free(kv.value);
    if (self.file_store) |*file_store| file_store.unwatch(kv.value) catch {};
}

pub fn set_save_all_hook(self: *Self, hook: SaveAllHook) void {
    self.save_all_hook = hook;
}

pub fn set_shown_hook(self: *Self, hook: ShownHook) void {
    self.shown_hook = hook;
    var i = self.shown.valueIterator();
    while (i.next()) |abs_path| hook.shown(hook.ctx, abs_path.*);
}

fn update_shown(self: *Self, buffer: *Buffer) void {
    if (buffer.hidden or buffer.is_ephemeral()) return self.unshow_buffer(buffer);
    if (self.shown.contains(buffer)) return;
    const abs_path = (self.resolve_abs_path(buffer) catch return) orelse return;
    self.shown.put(self.allocator, buffer, abs_path) catch return self.allocator.free(abs_path);
    if (self.shown_hook) |hook| hook.shown(hook.ctx, abs_path);
}

fn unshow_buffer(self: *Self, buffer: *Buffer) void {
    const kv = self.shown.fetchRemove(buffer) orelse return;
    defer self.allocator.free(kv.value);
    if (self.shown_hook) |hook| hook.hidden(hook.ctx, kv.value);
}

fn unwatch_all(self: *Self) void {
    var i = self.buffers.valueIterator();
    while (i.next()) |buffer| self.unwatch_buffer(buffer.*);
}

fn buffer_for_watched_path(self: *const Self, abs_path: []const u8) ?*Buffer {
    var i = self.watched.iterator();
    while (i.next()) |p|
        if (std.mem.eql(u8, p.value_ptr.*, abs_path))
            return p.key_ptr.*;
    return null;
}

pub fn receive_file_store_message(self: *Self, from: tp.pid_ref, m: tp.message) LoadResult {
    if (FileStore.reply_id(m)) |id| {
        if (self.saves.contains(id)) {
            self.save_progress(id, m);
            return .nochange;
        }
        return self.load_progress(id, m);
    }
    var path: []const u8 = undefined;
    var from_path: []const u8 = undefined;
    var event_type: FileStore.EventType = undefined;
    var object_type: FileStore.ObjectType = undefined;
    var exists: bool = false;
    if (m.match(.{ "FS", "exists", tp.extract(&path), tp.extract(&exists) }) catch false) {
        return self.file_exists_checked(path, exists);
    } else if (m.match(.{ "FS", "change", tp.extract(&path), tp.extract(&event_type), tp.extract(&object_type) }) catch false) {
        return self.file_changed(path, event_type, object_type);
    } else if (m.match(.{ "FS", "rename", tp.extract(&from_path), tp.extract(&path), tp.extract(&object_type) }) catch false) {
        return self.file_renamed(from_path, path, object_type);
    } else if (m.match(.{ "FS", "ready" }) catch false) {
        self.set_file_store(.{ .pid = from.clone() });
    }
    return .nochange;
}

fn file_exists_checked(self: *Self, abs_path: []const u8, exists: bool) LoadResult {
    const buffer = self.buffer_for_watched_path(abs_path) orelse return .nochange;
    if (buffer.file_exists and !exists) return self.file_gone(buffer, null);
    if (exists and buffer.file_state == .deleted_on_disk) return self.file_replaced(buffer);
    return .nochange;
}

fn file_changed(self: *Self, abs_path: []const u8, event_type: FileStore.EventType, object_type: FileStore.ObjectType) LoadResult {
    if (object_type == .dir) return .nochange;
    const buffer = self.buffer_for_watched_path(abs_path) orelse return .nochange;
    return switch (event_type) {
        .deleted => self.file_gone(buffer, null),
        .created, .modified => self.file_replaced(buffer),
        .closed => .nochange,
    };
}

fn file_renamed(self: *Self, from_path: []const u8, to_path: []const u8, _: FileStore.ObjectType) LoadResult {
    var result: LoadResult = .nochange;
    if (self.buffer_for_watched_path(from_path)) |buffer|
        result = self.file_gone(buffer, to_path);
    if (self.buffer_for_watched_path(to_path)) |buffer| switch (self.file_replaced(buffer)) {
        .nochange => {},
        else => |replaced| result = replaced,
    };
    return result;
}

fn file_gone(self: *Self, buffer: *Buffer, renamed_to: ?[]const u8) LoadResult {
    if (buffer.hidden and !buffer.is_dirty()) {
        self.delete_buffer(buffer);
        return .modified;
    }
    buffer.file_exists = false;
    buffer.file_state = .deleted_on_disk;
    if (renamed_to) |to_path|
        log.warn("{s} was renamed to {s}", .{ buffer.get_file_path(), to_path })
    else
        log.warn("{s} was deleted on disk", .{buffer.get_file_path()});
    return .modified;
}

fn file_replaced(self: *Self, buffer: *Buffer) LoadResult {
    buffer.file_exists = true;
    if (self.find_reload(buffer.to_ref())) |pending| {
        pending.reload.?.state = .superseded;
        return .nochange;
    }
    buffer.file_state = .changed_on_disk;
    if (buffer.is_dirty()) {
        self.reload(buffer, .compare) catch |e|
            log.err("compare {s} failed: {t}", .{ buffer.get_file_path(), e });
        return .modified;
    }
    if (buffer.hidden) return .changed_on_disk;
    self.reload(buffer, .external) catch |e|
        log.err("reload {s} failed: {t}", .{ buffer.get_file_path(), e });
    return .modified;
}

const log = std.log.scoped(.buffer_manager);
const perf_log = std.log.scoped(.buffer_io);
