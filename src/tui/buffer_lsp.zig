const std = @import("std");
const cbor = @import("cbor");
const Buffer = @import("Buffer");
const project_manager = @import("project_manager");
const file_type_config = @import("file_type_config");
const tui = @import("tui.zig");

pub fn file_type(buffer: *Buffer) ?file_type_config {
    if (buffer.file_type_name) |name| return file_type_config.get(name) catch null;
    const content = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
    const ft = file_type_config.guess_file_type(buffer.get_file_path(), content) orelse return null;
    buffer.file_type_name = ft.name;
    buffer.file_type_icon = ft.icon orelse file_type_config.default.icon;
    buffer.file_type_color = ft.color orelse file_type_config.default.color;
    return ft;
}

pub const Overrides = struct {
    language_server: ?cbor.Raw = null,
    language_server_settings: ?[]const u8 = null,
    language_id: ?[]const u8 = null,
    formatter: ?cbor.Raw = null,
};

pub fn editorconfig_values(buffer: *Buffer) ?cbor.Raw {
    const buffer_manager = tui.get_buffer_manager() orelse return null;
    return tui.get_editorconfig_values(buffer_manager.get_shown_path(buffer) orelse return null);
}

const TrustState = tui.EditorConfigTrust.State;

pub fn trust(buffer: *Buffer, key: []const u8, value: cbor.Raw) TrustState {
    if (is_empty(value)) return .trusted;
    const buffer_manager = tui.get_buffer_manager() orelse return .rejected;
    const abs_path = buffer_manager.get_shown_path(buffer) orelse return .rejected;
    return tui.editorconfig_trust().check(key, value, abs_path) catch |e| {
        std.log.err("editorconfig {s}: {t}", .{ key, e });
        return .rejected;
    };
}

fn is_empty(value: cbor.Raw) bool {
    var array = value.bytes;
    if (cbor.decodeArrayHeader(&array)) |len| return len == 0 else |_| {}
    var map = value.bytes;
    if (cbor.decodeMapHeader(&map)) |len| return len == 0 else |_| {}
    return false;
}

fn trust_overrides(buffer: *Buffer, overrides: Overrides) TrustState {
    const server: TrustState = if (overrides.language_server) |argv| trust(buffer, "language_server", argv) else .trusted;
    const settings: TrustState = if (overrides.language_server_settings) |json| blk: {
        const cb = cbor.fromJsonAlloc(buffer.external_allocator, json) catch break :blk .rejected;
        defer buffer.external_allocator.free(cb);
        break :blk trust(buffer, "language_server_settings", .{ .bytes = cb });
    } else .trusted;
    if (server == .rejected or settings == .rejected) return .rejected;
    if (server == .asking or settings == .asking) return .asking;
    return .trusted;
}

fn waits_for_editorconfig(buffer: *Buffer) bool {
    if (!tui.config().enable_editorconfig) return false;
    const buffer_manager = tui.get_buffer_manager() orelse return false;
    const abs_path = buffer_manager.get_shown_path(buffer) orelse return false;
    return tui.get_editorconfig_values(abs_path) == null;
}

pub fn read_overrides(map: cbor.Raw) cbor.Error!Overrides {
    const info = @typeInfo(Overrides);
    var o: Overrides = .{};
    var iter = map.bytes;
    var len = try cbor.decodeMapHeader(&iter);
    while (len > 0) : (len -= 1) {
        var key: []const u8 = undefined;
        if (!try cbor.matchString(&iter, &key)) return error.InvalidMapType;
        var value: cbor.Raw = undefined;
        if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidMapType;
        if (cbor.isNull(value.bytes)) continue;
        inline for (info.@"struct".field_names, info.@"struct".field_types) |name, T| if (std.mem.eql(u8, key, name)) {
            var typed: @typeInfo(T).optional.child = undefined;
            if (cbor.matchValue(&value.bytes, cbor.extract(&typed)) catch false)
                @field(o, name) = typed;
        };
    }
    return o;
}

/// The strings point into argv.
pub fn argv_alloc(allocator: std.mem.Allocator, argv: cbor.Raw) (cbor.Error || error{OutOfMemory})![]const []const u8 {
    var iter = argv.bytes;
    const len = try cbor.decodeArrayHeader(&iter);
    const args = try allocator.alloc([]const u8, len);
    errdefer allocator.free(args);
    for (args) |*arg| if (!try cbor.matchString(&iter, arg)) return error.InvalidArrayType;
    return args;
}

pub fn open(buffer: *Buffer) void {
    if (buffer.lsp_state == .open or buffer.ephemeral == .generated) return;
    if (waits_for_editorconfig(buffer)) {
        buffer.lsp_state = .pending;
        return;
    }
    buffer.lsp_state = .closed;
    var ft = file_type(buffer) orelse return;
    const overrides: Overrides = if (editorconfig_values(buffer)) |map| read_overrides(map) catch |e| blk: {
        std.log.err("editorconfig values: {t}", .{e});
        break :blk .{};
    } else .{};
    switch (trust_overrides(buffer, overrides)) {
        .trusted => {},
        .asking => {
            buffer.lsp_state = .pending;
            return;
        },
        .rejected => return,
    }
    const allocator = buffer.external_allocator;
    const language_server_override = if (overrides.language_server) |argv| argv_alloc(allocator, argv) catch |e|
        return std.log.err("editorconfig language_server: {t}", .{e}) else null;
    defer if (language_server_override) |argv| allocator.free(argv);
    if (language_server_override) |argv| ft.language_server = argv;
    if (overrides.language_server_settings) |settings| ft.language_server_settings = settings;
    if (overrides.language_id) |language_id| ft.language_id = language_id;
    const language_server = ft.language_server orelse return;
    if (language_server.len == 0) return;
    const content = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
    project_manager.did_open(buffer.get_file_path(), ft, buffer.lsp_version, buffer.content_hash(), content, false) catch |e|
        return std.log.err("did_open failed: {t}", .{e});
    buffer.lsp_state = .open;
    buffer.lsp_root = buffer.root;
}

pub fn open_pending(buffer: *Buffer) void {
    if (buffer.lsp_state == .pending) open(buffer);
}

pub fn close(buffer: *Buffer) void {
    if (buffer.lsp_state == .pending) buffer.lsp_state = .closed;
    if (buffer.lsp_state != .open) return;
    buffer.lsp_state = .closed;
    buffer.lsp_root = null;
    project_manager.did_close(buffer.get_file_path()) catch {};
}

pub fn reopen(buffer: *Buffer) void {
    buffer.lsp_state = .closed;
    open(buffer);
}

/// send the difference between the root that the language server has and the current root
pub fn sync(buffer: *Buffer) !void {
    if (buffer.lsp_state != .open) return open(buffer);
    const old_root = buffer.lsp_root orelse return;
    if (old_root == buffer.root) return;
    const eol_mode = buffer.file_eol_mode;
    const edit_set = try buffer.edit_set_between(old_root, buffer.root, eol_mode);
    buffer.lsp_version += 1;
    buffer.lsp_root = buffer.root;
    (if (edit_set) |edit_set_|
        project_manager.did_change(buffer.get_file_path(), buffer.lsp_version, buffer.content_hash(), .{ .bytes = edit_set_.edit_set })
    else
        project_manager.did_change_full(buffer.get_file_path(), buffer.lsp_version, buffer.content_hash(), buffer.store_to_string_cached(buffer.root, eol_mode))) catch {};
}
