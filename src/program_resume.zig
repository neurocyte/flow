const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_sequence_bytes: usize = 2048;

const osc_prefix = "\x1b]7577;";
const mac_prefix = ":mac=";
const osc_terminator = "\x1b\\";

var last_timestamp_sec: std.atomic.Value(i64) = .init(0);

pub fn next_timestamp_sec(now_sec: i64) i64 {
    var previous_sec = last_timestamp_sec.load(.monotonic);
    while (true) {
        const clamped_sec = @max(now_sec, previous_sec);
        if (clamped_sec == previous_sec) return clamped_sec;
        previous_sec = last_timestamp_sec.cmpxchgWeak(
            previous_sec,
            clamped_sec,
            .monotonic,
            .monotonic,
        ) orelse return clamped_sec;
    }
}

pub fn format_report(
    allocator: std.mem.Allocator,
    token: []const u8,
    pid: i32,
    timestamp_sec: i64,
    argv: []const []const u8,
    cwd: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    if (token.len == 0 or pid <= 0 or timestamp_sec <= 0 or argv.len == 0) return null;
    const effective_cwd: ?[]const u8 = if (cwd) |dir| (if (dir.len > 0) dir else null) else null;
    if (effective_cwd) |dir| {
        if (try format_report_into(allocator, token, pid, timestamp_sec, argv, dir)) |sequence|
            return sequence;
    }
    return format_report_into(allocator, token, pid, timestamp_sec, argv, null);
}

pub fn format_clear(
    allocator: std.mem.Allocator,
    token: []const u8,
    pid: i32,
    timestamp_sec: i64,
) error{OutOfMemory}!?[]u8 {
    if (token.len == 0 or pid <= 0 or timestamp_sec <= 0) return null;
    var buffer: [max_sequence_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.writeAll(osc_prefix) catch return null;
    const body_start = writer.end;
    writer.print("pid={d}:time={d}:clear=1", .{ pid, timestamp_sec }) catch return null;
    const body = buffer[body_start..writer.end];
    append_mac_and_terminator(&writer, body, token) catch return null;
    return try allocator.dupe(u8, writer.buffered());
}

fn format_report_into(
    allocator: std.mem.Allocator,
    token: []const u8,
    pid: i32,
    timestamp_sec: i64,
    argv: []const []const u8,
    cwd: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    var buffer: [max_sequence_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.writeAll(osc_prefix) catch return null;
    const body_start = writer.end;
    writer.print("pid={d}:time={d}:argv=", .{ pid, timestamp_sec }) catch return null;
    for (argv, 0..) |arg, index| {
        if (index > 0) writer.writeByte(',') catch return null;
        std.base64.standard.Encoder.encodeWriter(&writer, arg) catch return null;
    }
    if (cwd) |dir| {
        writer.writeAll(":cwd=") catch return null;
        std.base64.standard.Encoder.encodeWriter(&writer, dir) catch return null;
    }
    const body = buffer[body_start..writer.end];
    append_mac_and_terminator(&writer, body, token) catch return null;
    return try allocator.dupe(u8, writer.buffered());
}

fn append_mac_and_terminator(writer: *std.Io.Writer, body: []const u8, token: []const u8) std.Io.Writer.Error!void {
    var hasher = Sha256.init(.{});
    hasher.update(body);
    hasher.update(":");
    hasher.update(token);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const mac_hex = std.fmt.bytesToHex(digest, .lower);
    try writer.writeAll(mac_prefix);
    try writer.writeAll(&mac_hex);
    try writer.writeAll(osc_terminator);
}

test "format_report exact wire format and sha256 mac vector" {
    const allocator = std.testing.allocator;
    const argv = [_][]const u8{ "/usr/bin/flow", "--restore-session-file", "/tmp/sess" };

    const with_cwd = (try format_report(allocator, "secret-token", 4242, 1700000000, &argv, "/tmp/proj")).?;
    defer allocator.free(with_cwd);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=4242:time=1700000000:argv=L3Vzci9iaW4vZmxvdw==,LS1yZXN0b3JlLXNlc3Npb24tZmlsZQ==,L3RtcC9zZXNz:cwd=L3RtcC9wcm9q:mac=3c664cbe711a405f8709fe1ebd1982b26ebcb6df3719a1883222cebf89c958ef\x1b\\",
        with_cwd,
    );

    const without_cwd = (try format_report(allocator, "secret-token", 4242, 1700000000, &argv, null)).?;
    defer allocator.free(without_cwd);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=4242:time=1700000000:argv=L3Vzci9iaW4vZmxvdw==,LS1yZXN0b3JlLXNlc3Npb24tZmlsZQ==,L3RtcC9zZXNz:mac=638e566b64d47eb8d41810456f623d0af9b9e4f804e6d29135ef52be29f79860\x1b\\",
        without_cwd,
    );

    const empty_cwd = (try format_report(allocator, "secret-token", 4242, 1700000000, &argv, "")).?;
    defer allocator.free(empty_cwd);
    try std.testing.expectEqualStrings(without_cwd, empty_cwd);
}

test "format_report uses standard base64 alphabet with padding" {
    const allocator = std.testing.allocator;
    const raw_bytes = [_]u8{ 0xfb, 0xff, 0xfe, 0x01 };
    const argv = [_][]const u8{&raw_bytes};
    const sequence = (try format_report(allocator, "tok", 7, 1700000000, &argv, null)).?;
    defer allocator.free(sequence);
    try std.testing.expect(std.mem.indexOf(u8, sequence, ":argv=+//+AQ==:mac=") != null);
}

test "format_report drops cwd when combined length exceeds max_sequence_bytes" {
    const allocator = std.testing.allocator;
    const long_arg: [1440]u8 = @splat('a');
    const long_cwd: [12]u8 = @splat('b');
    const argv = [_][]const u8{&long_arg};

    const exact_with_cwd = (try format_report(allocator, "tok", 100, 1700000000, &argv, &long_cwd)).?;
    defer allocator.free(exact_with_cwd);
    try std.testing.expectEqual(max_sequence_bytes, exact_with_cwd.len);
    try std.testing.expect(std.mem.indexOf(u8, exact_with_cwd, ":cwd=") != null);

    const fallback_without_cwd = (try format_report(allocator, "tok", 1000, 1700000000, &argv, &long_cwd)).?;
    defer allocator.free(fallback_without_cwd);
    const expected_without_cwd = (try format_report(allocator, "tok", 1000, 1700000000, &argv, null)).?;
    defer allocator.free(expected_without_cwd);
    try std.testing.expect(fallback_without_cwd.len < max_sequence_bytes);
    try std.testing.expect(std.mem.indexOf(u8, fallback_without_cwd, ":cwd=") == null);
    try std.testing.expectEqualStrings(expected_without_cwd, fallback_without_cwd);
}

test "format_report enforces max_sequence_bytes without cwd" {
    const allocator = std.testing.allocator;
    const boundary_arg: [1455]u8 = @splat('a');
    const argv = [_][]const u8{&boundary_arg};

    const exact_fit = (try format_report(allocator, "tok", 1000, 1700000000, &argv, null)).?;
    defer allocator.free(exact_fit);
    try std.testing.expectEqual(max_sequence_bytes, exact_fit.len);

    const exact_fit_after_cwd_drop = (try format_report(allocator, "tok", 1000, 1700000000, &argv, "/tmp")).?;
    defer allocator.free(exact_fit_after_cwd_drop);
    try std.testing.expectEqualStrings(exact_fit, exact_fit_after_cwd_drop);

    const over_by_one_byte = try format_report(allocator, "tok", 10000, 1700000000, &argv, null);
    try std.testing.expect(over_by_one_byte == null);

    const over_with_cwd = try format_report(allocator, "tok", 10000, 1700000000, &argv, "/tmp");
    try std.testing.expect(over_with_cwd == null);
}

test "format_report rejects invalid inputs" {
    const allocator = std.testing.allocator;
    const argv = [_][]const u8{"/usr/bin/flow"};
    const empty_argv: []const []const u8 = &.{};

    try std.testing.expect(try format_report(allocator, "", 4242, 1700000000, &argv, "/tmp") == null);
    try std.testing.expect(try format_report(allocator, "secret", 4242, 1700000000, empty_argv, "/tmp") == null);
    try std.testing.expect(try format_report(allocator, "secret", 0, 1700000000, &argv, "/tmp") == null);
    try std.testing.expect(try format_report(allocator, "secret", -1, 1700000000, &argv, "/tmp") == null);
    try std.testing.expect(try format_report(allocator, "secret", 4242, 0, &argv, "/tmp") == null);
    try std.testing.expect(try format_report(allocator, "secret", 4242, -5, &argv, "/tmp") == null);
}

test "format_clear exact wire format and validation" {
    const allocator = std.testing.allocator;

    const clear_sequence = (try format_clear(allocator, "secret-token", 4242, 1700000001)).?;
    defer allocator.free(clear_sequence);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=4242:time=1700000001:clear=1:mac=193f79b903a096e91e7d15d96342f6be7325a55f82ece8caab19b9822b8e9755\x1b\\",
        clear_sequence,
    );

    try std.testing.expect(try format_clear(allocator, "", 4242, 1700000001) == null);
    try std.testing.expect(try format_clear(allocator, "secret", 0, 1700000001) == null);
    try std.testing.expect(try format_clear(allocator, "secret", 4242, 0) == null);
}

test "next_timestamp_sec is monotonically non-decreasing" {
    const saved_sec = last_timestamp_sec.swap(0, .monotonic);
    defer last_timestamp_sec.store(saved_sec, .monotonic);

    try std.testing.expectEqual(@as(i64, 1700000010), next_timestamp_sec(1700000010));
    try std.testing.expectEqual(@as(i64, 1700000010), next_timestamp_sec(1700000010));
    try std.testing.expectEqual(@as(i64, 1700000010), next_timestamp_sec(1700000005));
    try std.testing.expectEqual(@as(i64, 1700000015), next_timestamp_sec(1700000015));
    try std.testing.expectEqual(@as(i64, 1700000015), next_timestamp_sec(100));
}
