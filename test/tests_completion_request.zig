const std = @import("std");

const CompletionRequest = @import("tui").exports.editor.Editor.test_internal.CompletionRequest;

const a = std.testing.allocator;

test "done without a pending request is ignored" {
    var request: CompletionRequest = .{};
    try std.testing.expect(request.finish(1) == null);
    try std.testing.expect(request.get(1) == null);
}

test "a reply with an old token changes nothing" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const old = CompletionRequest.next_token(&last);
    request.start(old, 3, 7);
    var done = request.finish(old) orelse return error.TestUnexpectedResult;
    done.deinit(a);

    const new = CompletionRequest.next_token(&last);
    request.start(new, 4, 2);
    try std.testing.expect(new != old);

    try std.testing.expect(request.get(old) == null);
    try std.testing.expect(request.finish(old) == null);

    const state = request.get(new) orelse return error.TestUnexpectedResult;
    try state.data.appendSlice(a, "item");
    try std.testing.expectEqual(@as(usize, 4), state.row);

    var result = request.finish(new) orelse return error.TestUnexpectedResult;
    defer result.deinit(a);
    try std.testing.expectEqualStrings("item", result.data.items);
    try std.testing.expect(request.is_pending() == null);
}

test "a dropped request frees its items" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const token = CompletionRequest.next_token(&last);
    request.start(token, 0, 0);
    const state = request.get(token) orelse return error.TestUnexpectedResult;
    try state.data.appendSlice(a, "item");
    request.deinit(a);
    try std.testing.expect(request.get(token) == null);
}

test "tokens skip zero when they wrap" {
    var last: u32 = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, 1), CompletionRequest.next_token(&last));
}
