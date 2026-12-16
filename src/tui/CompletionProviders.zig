const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const command = @import("command");
const Buffer = @import("Buffer");

const Self = @This();

pub const Id = u32;

pub const Provider = struct {
    id: Id,
    name: []const u8,
    tag: []const u8,
    file_types: []const []const u8,
    trigger_chars: []const u8,
    priority: i32,
    reply: command.Reply,

    fn deinit(self: *Provider, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.tag);
        free_strings(allocator, self.file_types);
        allocator.free(self.trigger_chars);
    }

    pub fn handles(self: *const Provider, file_type: []const u8) bool {
        if (self.file_types.len == 0) return true;
        for (self.file_types) |ft| if (std.mem.eql(u8, ft, file_type)) return true;
        return false;
    }

    pub fn has_trigger_char(self: *const Provider, char: u8) bool {
        return std.mem.indexOfScalar(u8, self.trigger_chars, char) != null;
    }
};

pub const TriggerKind = enum { invoked, trigger_character, incomplete };
pub const Progress = enum { more, final, incomplete };

pub const timeout_us = 10 * std.time.us_per_s;

pub const Request = struct {
    token: u32,
    buffer_id: Buffer.Id,
    file_path: []const u8,
    file_type: []const u8,
    line: usize,
    character: usize,
    trigger_kind: TriggerKind,
    trigger_char: ?u8,
    prefix: []const u8,
};

providers: std.ArrayList(Provider) = .empty,
last_id: Id = 0,

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    for (self.providers.items) |*provider| provider.deinit(allocator);
    self.providers.deinit(allocator);
}

pub const RegisterError = error{ OutOfMemory, InvalidCompletionProvider, AlreadyRegistered } || cbor.Error;

pub const max_tag_cols = 8;

/// registration is a map: {name, tag, file_types, trigger_chars, priority}
/// an actor registers at most one provider
pub fn register(self: *Self, allocator: std.mem.Allocator, registration: cbor.Raw, reply: command.Reply) RegisterError!Id {
    if (self.find_actor(reply.piid) != null) return error.AlreadyRegistered;
    var name: ?[]const u8 = null;
    var tag: ?[]const u8 = null;
    var priority: i32 = 0;
    var file_types: std.ArrayList([]const u8) = .empty;
    defer file_types.deinit(allocator);
    var trigger_chars: std.ArrayList(u8) = .empty;
    defer trigger_chars.deinit(allocator);

    var iter = registration.bytes;
    var len = cbor.decodeMapHeader(&iter) catch return error.InvalidCompletionProvider;
    while (len > 0) : (len -= 1) {
        var field: []const u8 = undefined;
        if (!try cbor.matchString(&iter, &field)) return error.InvalidCompletionProvider;
        if (std.mem.eql(u8, field, "name")) {
            var value: []const u8 = undefined;
            if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidCompletionProvider;
            name = value;
        } else if (std.mem.eql(u8, field, "tag")) {
            var value: []const u8 = undefined;
            if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidCompletionProvider;
            tag = value;
        } else if (std.mem.eql(u8, field, "priority")) {
            if (!try cbor.matchValue(&iter, cbor.extract(&priority))) return error.InvalidCompletionProvider;
        } else if (std.mem.eql(u8, field, "file_types")) {
            var count = cbor.decodeArrayHeader(&iter) catch return error.InvalidCompletionProvider;
            while (count > 0) : (count -= 1) {
                var value: []const u8 = undefined;
                if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidCompletionProvider;
                try file_types.append(allocator, value);
            }
        } else if (std.mem.eql(u8, field, "trigger_chars")) {
            var count = cbor.decodeArrayHeader(&iter) catch return error.InvalidCompletionProvider;
            while (count > 0) : (count -= 1) {
                var value: []const u8 = undefined;
                if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidCompletionProvider;
                if (value.len != 1) return error.InvalidCompletionProvider;
                try trigger_chars.append(allocator, value[0]);
            }
        } else try cbor.skipValue(&iter);
    }
    const name_ = name orelse return error.InvalidCompletionProvider;
    const tag_ = tag orelse return error.InvalidCompletionProvider;
    if (name_.len == 0 or tag_.len == 0) return error.InvalidCompletionProvider;
    if (!std.unicode.utf8ValidateSlice(tag_)) return error.InvalidCompletionProvider;

    const owned_name = try allocator.dupe(u8, name_);
    errdefer allocator.free(owned_name);
    const owned_tag = try allocator.dupe(u8, tag_);
    errdefer allocator.free(owned_tag);
    const owned_trigger_chars = try allocator.dupe(u8, trigger_chars.items);
    errdefer allocator.free(owned_trigger_chars);
    const owned_file_types = try dupe_strings(allocator, file_types.items);
    errdefer free_strings(allocator, owned_file_types);
    const provider = try self.providers.addOne(allocator);
    provider.* = .{
        .id = next_id(&self.last_id),
        .name = owned_name,
        .tag = owned_tag,
        .file_types = owned_file_types,
        .trigger_chars = owned_trigger_chars,
        .priority = priority,
        .reply = reply,
    };
    return provider.id;
}

fn dupe_strings(allocator: std.mem.Allocator, strings: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const result = try allocator.alloc([]const u8, strings.len);
    var n: usize = 0;
    errdefer {
        for (result[0..n]) |string| allocator.free(string);
        allocator.free(result);
    }
    for (strings) |string| {
        result[n] = try allocator.dupe(u8, string);
        n += 1;
    }
    return result;
}

fn free_strings(allocator: std.mem.Allocator, strings: []const []const u8) void {
    for (strings) |string| allocator.free(string);
    allocator.free(strings);
}

fn next_id(last: *Id) Id {
    last.* +%= 1;
    if (last.* == 0) last.* = 1;
    return last.*;
}

pub fn get(self: *Self, id: Id) ?*Provider {
    for (self.providers.items) |*provider| if (provider.id == id) return provider;
    return null;
}

fn find_actor(self: *const Self, actor: tp.piid) ?usize {
    for (self.providers.items, 0..) |provider, i| if (provider.reply.piid == actor) return i;
    return null;
}

pub fn actor_exited(self: *Self, allocator: std.mem.Allocator, actor: tp.piid) ?Id {
    const i = self.find_actor(actor) orelse return null;
    const id = self.providers.items[i].id;
    self.remove_at(allocator, i);
    return id;
}

pub fn remove(self: *Self, allocator: std.mem.Allocator, id: Id) void {
    for (self.providers.items, 0..) |provider, i| if (provider.id == id) return self.remove_at(allocator, i);
}

fn remove_at(self: *Self, allocator: std.mem.Allocator, i: usize) void {
    var provider = self.providers.orderedRemove(i);
    provider.deinit(allocator);
}

pub fn wants(provider: *const Provider, request: *const Request) bool {
    if (!provider.handles(request.file_type)) return false;
    return switch (request.trigger_kind) {
        .invoked, .incomplete => true,
        .trigger_character => provider.has_trigger_char(request.trigger_char orelse return false),
    };
}

pub fn send_request(self: *const Self, request: *const Request) void {
    for (self.providers.items) |*provider| if (wants(provider, request)) send(provider, request);
}

fn send(provider: *const Provider, request: *const Request) void {
    var trigger_char_buf: [1]u8 = undefined;
    const trigger_char: ?[]const u8 = if (request.trigger_char) |c| blk: {
        trigger_char_buf[0] = c;
        break :blk &trigger_char_buf;
    } else null;
    _ = provider.reply.send(.{
        "completion_request",
        request.token,
        request.buffer_id,
        request.file_path,
        request.line,
        request.character,
        request.trigger_kind,
        trigger_char,
        request.prefix,
    });
}

pub fn send_request_to(self: *Self, id: Id, request: *const Request) bool {
    const provider = self.get(id) orelse return false;
    send(provider, request);
    return true;
}

pub fn send_accepted(self: *Self, token: u32, id: Id, index: usize, label: []const u8) void {
    const provider = self.get(id) orelse return;
    _ = provider.reply.send(.{ "completion_accepted", token, index, label });
}

pub fn send_cancel(self: *Self, token: u32, id: Id) void {
    const provider = self.get(id) orelse return;
    _ = provider.reply.send(.{ "completion_cancel", token });
}
