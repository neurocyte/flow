const std = @import("std");
const cbor = @import("cbor");
const tp = @import("thespian");
const command = @import("command");

const CompletionProviders = @import("tui").exports.CompletionProviders;

const a = std.testing.allocator;

fn reply(actor: usize) command.Reply {
    return .{ .piid = @fromBackingInt(actor), .id = 1 };
}

fn register(providers: *CompletionProviders, actor: usize, registration: anytype) !CompletionProviders.Id {
    var buf: [512]u8 = undefined;
    return providers.register(a, .{ .bytes = cbor.fmt(&buf, registration) }, reply(actor));
}

fn request(file_type: []const u8, trigger_char: ?u8) CompletionProviders.Request {
    return .{
        .token = 1,
        .buffer_id = @fromBackingInt(1),
        .file_path = "src/main.zig",
        .file_type = file_type,
        .line = 0,
        .character = 0,
        .trigger_kind = if (trigger_char == null) .invoked else .trigger_character,
        .trigger_char = trigger_char,
        .prefix = "",
    };
}

test "register keeps the fields of the registration" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    const id = try register(&providers, 7, .{
        .name = "spelling",
        .tag = "sp",
        .file_types = .{ "markdown", "text" },
        .trigger_chars = .{"@"},
        .priority = -5,
    });
    const provider = providers.get(id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("spelling", provider.name);
    try std.testing.expectEqualStrings("sp", provider.tag);
    try std.testing.expectEqual(@as(usize, 2), provider.file_types.len);
    try std.testing.expectEqualStrings("@", provider.trigger_chars);
    try std.testing.expectEqual(@as(i32, -5), provider.priority);
}

test "register needs a name and a tag" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    try std.testing.expectError(error.InvalidCompletionProvider, register(&providers, 1, .{ .tag = "x" }));
    try std.testing.expectError(error.InvalidCompletionProvider, register(&providers, 1, .{ .name = "x" }));
    try std.testing.expectError(error.InvalidCompletionProvider, register(&providers, 1, .{ .name = "x", .tag = "" }));
    try std.testing.expectError(error.InvalidCompletionProvider, register(&providers, 1, .{ .name = "x", .tag = "x", .trigger_chars = .{"ab"} }));
    try std.testing.expectError(error.InvalidCompletionProvider, register(&providers, 1, .{ .name = "x", .tag = "\xff" }));
    try std.testing.expectEqual(@as(usize, 0), providers.providers.items.len);
}

test "registrations get distinct ids" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    const first = try register(&providers, 1, .{ .name = "a", .tag = "a" });
    const second = try register(&providers, 2, .{ .name = "b", .tag = "b" });
    try std.testing.expect(first != second);
}

test "an actor registers only one provider" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    _ = try register(&providers, 1, .{ .name = "a", .tag = "a" });
    try std.testing.expectError(error.AlreadyRegistered, register(&providers, 1, .{ .name = "b", .tag = "b" }));
    try std.testing.expectEqual(@as(usize, 1), providers.providers.items.len);
}

test "a request goes only to providers that want it" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    const any = providers.get(try register(&providers, 1, .{ .name = "any", .tag = "a" })).?.*;
    const md = providers.get(try register(&providers, 2, .{ .name = "md", .tag = "m", .file_types = .{"markdown"}, .trigger_chars = .{"@"} })).?.*;

    try std.testing.expect(CompletionProviders.wants(&any, &request("zig", null)));
    try std.testing.expect(!CompletionProviders.wants(&md, &request("zig", null)));
    try std.testing.expect(CompletionProviders.wants(&md, &request("markdown", null)));
    try std.testing.expect(CompletionProviders.wants(&md, &request("markdown", '@')));
    try std.testing.expect(!CompletionProviders.wants(&md, &request("markdown", '.')));
    try std.testing.expect(!CompletionProviders.wants(&any, &request("zig", '.')));
}

test "an actor exit ends only the registration of that actor" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    const kept = try register(&providers, 1, .{ .name = "kept", .tag = "k" });
    const gone = try register(&providers, 2, .{ .name = "gone", .tag = "g" });
    try std.testing.expectEqual(@as(?CompletionProviders.Id, gone), providers.actor_exited(a, @fromBackingInt(2)));
    try std.testing.expectEqual(@as(?CompletionProviders.Id, null), providers.actor_exited(a, @fromBackingInt(2)));
    try std.testing.expect(providers.get(kept) != null);
    try std.testing.expect(providers.get(gone) == null);
}

test "remove ends one registration" {
    var providers: CompletionProviders = .{};
    defer providers.deinit(a);
    const first = try register(&providers, 1, .{ .name = "a", .tag = "a" });
    const second = try register(&providers, 2, .{ .name = "b", .tag = "b" });
    providers.remove(a, first);
    try std.testing.expect(providers.get(first) == null);
    try std.testing.expect(providers.get(second) != null);
}
