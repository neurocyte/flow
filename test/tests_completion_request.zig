const std = @import("std");

const CompletionRequest = @import("tui").exports.editor.Editor.test_internal.CompletionRequest;
const CompletionState = @import("tui").exports.editor.Editor.test_internal.CompletionState;
const CompletionItemSource = @import("tui").exports.editor.Editor.test_internal.CompletionItemSource;
const cbor = @import("cbor");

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
    try request.start(a, old, 3, 7);
    var done = request.finish(old) orelse return error.TestUnexpectedResult;
    done.deinit(a);

    const new = CompletionRequest.next_token(&last);
    try request.start(a, new, 4, 2);
    try std.testing.expect(new != old);

    try std.testing.expect(request.get(old) == null);
    try std.testing.expect(request.finish(old) == null);

    const state = request.get(new) orelse return error.TestUnexpectedResult;
    try (state.bucket(.lsp) orelse return error.TestUnexpectedResult).data.appendSlice(a, "item");
    try std.testing.expectEqual(@as(usize, 4), state.row);

    var result = request.finish(new) orelse return error.TestUnexpectedResult;
    defer result.deinit(a);
    const items = try result.dupe_items(a);
    defer a.free(items);
    try std.testing.expectEqualStrings("item", items);
    try std.testing.expect(request.is_pending() == null);
}

test "a dropped request frees its items" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const token = CompletionRequest.next_token(&last);
    try request.start(a, token, 0, 0);
    const state = request.get(token) orelse return error.TestUnexpectedResult;
    try (state.bucket(.lsp) orelse return error.TestUnexpectedResult).data.appendSlice(a, "item");
    request.deinit(a);
    try std.testing.expect(request.get(token) == null);
}

test "tokens skip zero when they wrap" {
    var last: u32 = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u32, 1), CompletionRequest.next_token(&last));
}

test "a request starts with one LSP bucket that is not done" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const token = CompletionRequest.next_token(&last);
    try request.start(a, token, 0, 0);
    const state = request.get(token) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), state.buckets.items.len);
    const lsp = state.bucket(.lsp) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!state.is_done());
    try std.testing.expect(state.is_empty());
    try std.testing.expect(!state.is_pushed());
    lsp.done = true;
    try std.testing.expect(state.is_done());
}

test "a request is done only when every bucket is done" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const token = CompletionRequest.next_token(&last);
    try request.start(a, token, 0, 0);
    const state = request.get(token) orelse return error.TestUnexpectedResult;
    const other = try state.add_bucket(a, .pushed);
    (state.bucket(.lsp) orelse return error.TestUnexpectedResult).done = true;
    try std.testing.expect(!state.is_done());
    other.done = true;
    try std.testing.expect(state.is_done());
}

test "items iterate over all buckets in order" {
    var last: u32 = 0;
    var request: CompletionRequest = .{};
    defer request.deinit(a);

    const token = CompletionRequest.next_token(&last);
    try request.start(a, token, 0, 0);
    const state = request.get(token) orelse return error.TestUnexpectedResult;
    _ = try state.add_bucket(a, .pushed); // an empty bucket is skipped
    const second = try state.add_bucket(a, .pushed);
    try (state.bucket(.lsp) orelse return error.TestUnexpectedResult).data.appendSlice(a, &.{ 0x61, 'a', 0x61, 'b' }); // "a", "b"
    try second.data.appendSlice(a, &.{ 0x61, 'c' }); // "c"
    try std.testing.expect(!state.is_empty());

    var iter = state.iterator();
    const expected = [_][]const u8{ &.{ 0x61, 'a' }, &.{ 0x61, 'b' }, &.{ 0x61, 'c' } };
    for (expected) |item| try std.testing.expectEqualSlices(u8, item, (try iter.next()) orelse return error.TestUnexpectedResult);
    try std.testing.expect(try iter.next() == null);
}

test "a request waits for each provider bucket" {
    var request: CompletionRequest = .{};
    defer request.deinit(a);
    try request.start(a, 1, 0, 0);
    const state = request.get(1) orelse return error.TestUnexpectedResult;
    _ = try state.add_bucket(a, .{ .provider = 3 });
    _ = try state.add_bucket(a, .{ .provider = 4 });

    (state.bucket(.lsp) orelse return error.TestUnexpectedResult).done = true;
    try std.testing.expect(!state.is_done());
    const three = state.bucket(.{ .provider = 3 }) orelse return error.TestUnexpectedResult;
    try three.data.appendSlice(a, "three");
    three.done = true;
    try std.testing.expect(!state.is_done());
    try std.testing.expect(state.bucket(.{ .provider = 5 }) == null);
    (state.bucket(.{ .provider = 4 }) orelse return error.TestUnexpectedResult).done = true;
    try std.testing.expect(state.is_done());
    try std.testing.expect(!state.is_pushed());

    var result = request.finish(1) orelse return error.TestUnexpectedResult;
    defer result.deinit(a);
    const items = try result.dupe_items(a);
    defer a.free(items);
    try std.testing.expectEqualStrings("three", items);
}

test "publish shows partial results, then merges" {
    var request: CompletionRequest = .{};
    defer request.deinit(a);
    try request.start(a, 1, 0, 0);
    const state = request.get(1) orelse return error.TestUnexpectedResult;
    _ = try state.add_bucket(a, .{ .provider = 3 });
    (state.bucket(.lsp) orelse return error.TestUnexpectedResult).done = true;

    try std.testing.expect(try request.publish(a, 1) == null);
    try std.testing.expect(!request.is_shown());

    try (state.bucket(.{ .provider = 3 }) orelse return error.TestUnexpectedResult).data.appendSlice(a, "one");
    {
        var first, const kind = try request.publish(a, 1) orelse return error.TestUnexpectedResult;
        defer first.deinit(a);
        try std.testing.expectEqual(.new, kind);
        try std.testing.expect(request.is_shown());
        try std.testing.expect(request.is_pending() != null);
    }

    const bucket = state.bucket(.{ .provider = 3 }) orelse return error.TestUnexpectedResult;
    try bucket.data.appendSlice(a, "two");
    bucket.done = true;
    var final, const kind = try request.publish(a, 1) orelse return error.TestUnexpectedResult;
    defer final.deinit(a);
    try std.testing.expectEqual(.merge, kind);
    try std.testing.expect(request.is_pending() == null);
    const items = try final.dupe_items(a);
    defer a.free(items);
    try std.testing.expectEqualStrings("onetwo", items);
}

test "publish of a request that is done at once is new" {
    var request: CompletionRequest = .{};
    defer request.deinit(a);
    try request.start(a, 1, 0, 0);
    (request.get(1).?.bucket(.lsp) orelse return error.TestUnexpectedResult).done = true;
    try std.testing.expect(try request.publish(a, 2) == null);
    var result, const kind = try request.publish(a, 1) orelse return error.TestUnexpectedResult;
    defer result.deinit(a);
    try std.testing.expectEqual(.new, kind);
    try std.testing.expect(request.is_pending() == null);
}

test "a refine request asks only the incomplete sources and keeps their items until they answer" {
    var shown: CompletionState = .{};
    defer shown.deinit(a);
    const lsp = try shown.add_bucket(a, .lsp);
    try lsp.data.appendSlice(a, "lsp");
    lsp.done = true;
    const provider = try shown.add_bucket(a, .{ .provider = 3 });
    try provider.data.appendSlice(a, "old");
    provider.done = true;
    provider.is_incomplete = true;
    try std.testing.expect(shown.has_incomplete());

    var request: CompletionRequest = .{};
    defer request.deinit(a);
    try request.start_refine(a, 2, 1, 4, &shown);
    try std.testing.expect(request.is_shown());
    const state = request.get(2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), state.col);
    try std.testing.expect(!state.has_incomplete());
    try std.testing.expect(!state.is_done());
    const kept = state.bucket(.lsp) orelse return error.TestUnexpectedResult;
    try std.testing.expect(kept.done and !kept.stale);
    const stale = state.bucket(.{ .provider = 3 }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(stale.stale and !stale.done);

    {
        var partial, const kind = try request.publish(a, 2) orelse return error.TestUnexpectedResult;
        defer partial.deinit(a);
        try std.testing.expectEqual(.merge, kind);
        const items = try partial.dupe_items(a);
        defer a.free(items);
        try std.testing.expectEqualStrings("lspold", items);
    }

    stale.refill();
    try stale.data.appendSlice(a, "new");
    stale.done = true;
    var final, _ = try request.publish(a, 2) orelse return error.TestUnexpectedResult;
    defer final.deinit(a);
    const items = try final.dupe_items(a);
    defer a.free(items);
    try std.testing.expectEqualStrings("lspnew", items);
}

test "the resolve value of an item names its source" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(CompletionItemSource{ .pushed = 4 }, CompletionItemSource.of(.{ .bytes = cbor.fmt(&buf, 4) }));
    try std.testing.expectEqual(CompletionItemSource{ .provider = .{ .id = 3, .index = 7 } }, CompletionItemSource.of(.{ .bytes = cbor.fmt(&buf, .{ 3, 7 }) }));
    try std.testing.expectEqual(CompletionItemSource.lsp, CompletionItemSource.of(.{ .bytes = cbor.fmt(&buf, .{ .label = "x", .data = 1 }) }));
    try std.testing.expectEqual(CompletionItemSource.lsp, CompletionItemSource.of(.empty));
}
