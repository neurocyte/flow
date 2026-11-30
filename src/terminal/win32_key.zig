//! win32-input-mode (DECSET 9001) key encoder.
//!
//! ConPTY requests this mode from its host terminal. Each key event is sent as
//! CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _ and ConPTY turns it into an INPUT_RECORD.
//! Virtual key and scan codes come from a static table of US PC layout key
//! positions, the same on every platform.

const std = @import("std");
const vaxis = @import("vaxis");
const Key = vaxis.Key;
const Event = @import("key.zig").Event;

const shift_pressed: u16 = 0x0010;
const left_ctrl_pressed: u16 = 0x0008;
const right_ctrl_pressed: u16 = 0x0004;
const left_alt_pressed: u16 = 0x0002;
const right_alt_pressed: u16 = 0x0001;
const numlock_on: u16 = 0x0020;
const capslock_on: u16 = 0x0080;
const enhanced_key: u16 = 0x0100;

const Def = struct {
    vk: u8,
    sc: u8,
    ext: bool = false,
    char: u16 = 0,
};

fn def(cp: u21) ?Def {
    return switch (cp) {
        'a'...'z' => .{ .vk = @intCast(cp - 0x20), .sc = letter_sc[cp - 'a'] },
        '1'...'9' => .{ .vk = @intCast(cp), .sc = @intCast(cp - '1' + 0x02) },
        '0' => .{ .vk = '0', .sc = 0x0b },
        '-' => .{ .vk = 0xbd, .sc = 0x0c },
        '=' => .{ .vk = 0xbb, .sc = 0x0d },
        '[' => .{ .vk = 0xdb, .sc = 0x1a },
        ']' => .{ .vk = 0xdd, .sc = 0x1b },
        ';' => .{ .vk = 0xba, .sc = 0x27 },
        '\'' => .{ .vk = 0xde, .sc = 0x28 },
        '`' => .{ .vk = 0xc0, .sc = 0x29 },
        '\\' => .{ .vk = 0xdc, .sc = 0x2b },
        ',' => .{ .vk = 0xbc, .sc = 0x33 },
        '.' => .{ .vk = 0xbe, .sc = 0x34 },
        '/' => .{ .vk = 0xbf, .sc = 0x35 },

        Key.escape => .{ .vk = 0x1b, .sc = 0x01, .char = 0x1b },
        Key.backspace => .{ .vk = 0x08, .sc = 0x0e, .char = 0x08 },
        Key.tab => .{ .vk = 0x09, .sc = 0x0f, .char = 0x09 },
        Key.enter => .{ .vk = 0x0d, .sc = 0x1c, .char = 0x0d },
        Key.space => .{ .vk = 0x20, .sc = 0x39, .char = ' ' },

        Key.f1...Key.f10 => .{ .vk = @intCast(0x70 + cp - Key.f1), .sc = @intCast(0x3b + cp - Key.f1) },
        Key.f11 => .{ .vk = 0x7a, .sc = 0x57 },
        Key.f12 => .{ .vk = 0x7b, .sc = 0x58 },
        Key.f13...Key.f23 => .{ .vk = @intCast(0x7c + cp - Key.f13), .sc = @intCast(0x64 + cp - Key.f13) },
        Key.f24 => .{ .vk = 0x87, .sc = 0x76 },

        Key.insert => .{ .vk = 0x2d, .sc = 0x52, .ext = true },
        Key.delete => .{ .vk = 0x2e, .sc = 0x53, .ext = true },
        Key.home => .{ .vk = 0x24, .sc = 0x47, .ext = true },
        Key.end => .{ .vk = 0x23, .sc = 0x4f, .ext = true },
        Key.page_up => .{ .vk = 0x21, .sc = 0x49, .ext = true },
        Key.page_down => .{ .vk = 0x22, .sc = 0x51, .ext = true },
        Key.left => .{ .vk = 0x25, .sc = 0x4b, .ext = true },
        Key.up => .{ .vk = 0x26, .sc = 0x48, .ext = true },
        Key.right => .{ .vk = 0x27, .sc = 0x4d, .ext = true },
        Key.down => .{ .vk = 0x28, .sc = 0x50, .ext = true },
        Key.print_screen => .{ .vk = 0x2c, .sc = 0x37, .ext = true },
        Key.pause => .{ .vk = 0x13, .sc = 0x45 },
        Key.menu => .{ .vk = 0x5d, .sc = 0x5d, .ext = true },
        Key.caps_lock => .{ .vk = 0x14, .sc = 0x3a },
        Key.num_lock => .{ .vk = 0x90, .sc = 0x45, .ext = true },
        Key.scroll_lock => .{ .vk = 0x91, .sc = 0x46 },

        Key.kp_0 => .{ .vk = 0x60, .sc = 0x52, .char = '0' },
        Key.kp_1 => .{ .vk = 0x61, .sc = 0x4f, .char = '1' },
        Key.kp_2 => .{ .vk = 0x62, .sc = 0x50, .char = '2' },
        Key.kp_3 => .{ .vk = 0x63, .sc = 0x51, .char = '3' },
        Key.kp_4 => .{ .vk = 0x64, .sc = 0x4b, .char = '4' },
        Key.kp_5 => .{ .vk = 0x65, .sc = 0x4c, .char = '5' },
        Key.kp_6 => .{ .vk = 0x66, .sc = 0x4d, .char = '6' },
        Key.kp_7 => .{ .vk = 0x67, .sc = 0x47, .char = '7' },
        Key.kp_8 => .{ .vk = 0x68, .sc = 0x48, .char = '8' },
        Key.kp_9 => .{ .vk = 0x69, .sc = 0x49, .char = '9' },
        Key.kp_multiply => .{ .vk = 0x6a, .sc = 0x37, .char = '*' },
        Key.kp_add => .{ .vk = 0x6b, .sc = 0x4e, .char = '+' },
        Key.kp_separator => .{ .vk = 0x6c, .sc = 0x00 },
        Key.kp_subtract => .{ .vk = 0x6d, .sc = 0x4a, .char = '-' },
        Key.kp_decimal => .{ .vk = 0x6e, .sc = 0x53, .char = '.' },
        Key.kp_divide => .{ .vk = 0x6f, .sc = 0x35, .ext = true, .char = '/' },
        Key.kp_enter => .{ .vk = 0x0d, .sc = 0x1c, .ext = true, .char = 0x0d },
        Key.kp_insert => .{ .vk = 0x2d, .sc = 0x52 },
        Key.kp_delete => .{ .vk = 0x2e, .sc = 0x53 },
        Key.kp_home => .{ .vk = 0x24, .sc = 0x47 },
        Key.kp_end => .{ .vk = 0x23, .sc = 0x4f },
        Key.kp_page_up => .{ .vk = 0x21, .sc = 0x49 },
        Key.kp_page_down => .{ .vk = 0x22, .sc = 0x51 },
        Key.kp_left => .{ .vk = 0x25, .sc = 0x4b },
        Key.kp_up => .{ .vk = 0x26, .sc = 0x48 },
        Key.kp_right => .{ .vk = 0x27, .sc = 0x4d },
        Key.kp_down => .{ .vk = 0x28, .sc = 0x50 },
        Key.kp_begin => .{ .vk = 0x0c, .sc = 0x4c },

        Key.left_shift => .{ .vk = 0x10, .sc = 0x2a },
        Key.right_shift => .{ .vk = 0x10, .sc = 0x36 },
        Key.left_control => .{ .vk = 0x11, .sc = 0x1d },
        Key.right_control => .{ .vk = 0x11, .sc = 0x1d, .ext = true },
        Key.left_alt => .{ .vk = 0x12, .sc = 0x38 },
        Key.right_alt => .{ .vk = 0x12, .sc = 0x38, .ext = true },
        Key.left_super, Key.left_meta => .{ .vk = 0x5b, .sc = 0x5b, .ext = true },
        Key.right_super, Key.right_meta => .{ .vk = 0x5c, .sc = 0x5c, .ext = true },

        Key.mute_volume => .{ .vk = 0xad, .sc = 0x20, .ext = true },
        Key.lower_volume => .{ .vk = 0xae, .sc = 0x2e, .ext = true },
        Key.raise_volume => .{ .vk = 0xaf, .sc = 0x30, .ext = true },
        Key.media_track_next => .{ .vk = 0xb0, .sc = 0x19, .ext = true },
        Key.media_track_previous => .{ .vk = 0xb1, .sc = 0x10, .ext = true },
        Key.media_stop => .{ .vk = 0xb2, .sc = 0x24, .ext = true },
        Key.media_play_pause => .{ .vk = 0xb3, .sc = 0x22, .ext = true },
        else => null,
    };
}

const letter_sc = [26]u8{
    0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
    0x31, 0x18, 0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c,
};

/// The character Windows reports for ctrl plus a US layout key, if any.
fn ctrlChar(cp: u21) ?u16 {
    return switch (cp) {
        'a'...'z' => @intCast(cp - 'a' + 1),
        '[' => 0x1b,
        '\\' => 0x1c,
        ']' => 0x1d,
        '-' => 0x1f,
        Key.enter => 0x0a,
        Key.backspace => 0x7f,
        else => null,
    };
}

fn lookupCodepoint(key: Key) u21 {
    if (key.base_layout_codepoint) |b| if (def(b) != null) return b;
    if (key.codepoint >= 'A' and key.codepoint <= 'Z') return key.codepoint + 0x20;
    return key.codepoint;
}

/// The character of a key event without text (releases, ctrl and alt chords).
fn derivedChar(key: Key) ?u21 {
    const cp = if (key.mods.shift) key.shifted_codepoint orelse key.codepoint else key.codepoint;
    if (cp < 0x20 or cp == 0x7f or (cp >= 0xd800 and cp <= 0xdfff) or (cp >= 0xe000 and cp <= 0xf8ff)) return null;
    if (cp >= 'a' and cp <= 'z' and key.mods.shift != key.mods.caps_lock) return cp - 0x20;
    return cp;
}

fn controlState(key: Key, d: ?Def) u16 {
    var cs: u16 = 0;
    if (key.mods.shift) cs |= shift_pressed;
    if (key.mods.ctrl) cs |= if (key.codepoint == Key.right_control) right_ctrl_pressed else left_ctrl_pressed;
    if (key.mods.alt) cs |= if (key.codepoint == Key.right_alt) right_alt_pressed else left_alt_pressed;
    if (key.mods.caps_lock) cs |= capslock_on;
    if (key.mods.num_lock) cs |= numlock_on;
    if (d) |d_| if (d_.ext) {
        cs |= enhanced_key;
    };
    return cs;
}

fn record(writer: *std.Io.Writer, vk: u8, sc: u8, uc: u16, down: bool, cs: u16) !void {
    try writer.print("\x1b[{d};{d};{d};{d};{d};1_", .{ vk, sc, uc, @intFromBool(down), cs });
}

pub fn encode(writer: *std.Io.Writer, key: Key, event: Event) !void {
    const down = event != .release;
    const d = def(lookupCodepoint(key));
    const cs = controlState(key, d);

    if (printableText(key)) |text| {
        var utf16: [2]u16 = undefined;
        const single = singleUnit(text, &utf16);
        if (d) |d_| if (single) |u| return record(writer, d_.vk, d_.sc, u, down, cs);
        // Text that is not one key and one UTF-16 unit goes as characters, like IME input.
        return encodeText(writer, text, down, cs);
    }

    const d_ = d orelse return;
    const uc: u16 = if (key.mods.ctrl and !key.mods.alt)
        ctrlChar(lookupCodepoint(key)) orelse d_.char
    else if (d_.char != 0)
        d_.char
    else if (derivedChar(key)) |c|
        if (c <= 0xffff) @intCast(c) else 0
    else
        0;
    try record(writer, d_.vk, d_.sc, uc, down, cs);
}

fn printableText(key: Key) ?[]const u8 {
    const text = key.text orelse return null;
    if (text.len == 0 or text[0] < 0x20 or text[0] == 0x7f) return null;
    return text;
}

fn singleUnit(text: []const u8, buf: *[2]u16) ?u16 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len != text.len) return null;
    const n = std.unicode.utf8ToUtf16Le(buf, text) catch return null;
    return if (n == 1) buf[0] else null;
}

fn encodeText(writer: *std.Io.Writer, text: []const u8, down: bool, cs: u16) !void {
    var it = (std.unicode.Utf8View.init(text) catch return).iterator();
    while (it.nextCodepointSlice()) |s| {
        var buf: [2]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&buf, s) catch continue;
        for (buf[0..n]) |u| try record(writer, 0, 0, u, down, cs);
    }
}

fn expectEncoded(expected: []const u8, key: Key, event: Event) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try encode(&writer, key, event);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "letter press and release" {
    try expectEncoded("\x1b[65;30;97;1;0;1_", .{ .codepoint = 'a', .text = "a" }, .press);
    try expectEncoded("\x1b[65;30;97;0;0;1_", .{ .codepoint = 'a' }, .release);
    try expectEncoded("\x1b[65;30;97;1;0;1_", .{ .codepoint = 'a', .text = "a" }, .repeat);
}

test "shift, ctrl and alt letters" {
    try expectEncoded("\x1b[65;30;65;1;16;1_", .{ .codepoint = 'a', .shifted_codepoint = 'A', .text = "A", .mods = .{ .shift = true } }, .press);
    try expectEncoded("\x1b[65;30;65;0;16;1_", .{ .codepoint = 'a', .shifted_codepoint = 'A', .mods = .{ .shift = true } }, .release);
    try expectEncoded("\x1b[65;30;1;1;8;1_", .{ .codepoint = 'a', .mods = .{ .ctrl = true } }, .press);
    try expectEncoded("\x1b[65;30;97;1;2;1_", .{ .codepoint = 'a', .mods = .{ .alt = true } }, .press);
    try expectEncoded("\x1b[219;26;27;1;8;1_", .{ .codepoint = '[', .mods = .{ .ctrl = true } }, .press);
}

test "enter, arrows and function keys" {
    try expectEncoded("\x1b[13;28;10;1;8;1_", .{ .codepoint = Key.enter, .mods = .{ .ctrl = true } }, .press);
    try expectEncoded("\x1b[13;28;13;1;16;1_", .{ .codepoint = Key.enter, .mods = .{ .shift = true } }, .press);
    try expectEncoded("\x1b[13;28;13;0;16;1_", .{ .codepoint = Key.enter, .mods = .{ .shift = true } }, .release);
    try expectEncoded("\x1b[38;72;0;1;264;1_", .{ .codepoint = Key.up, .mods = .{ .ctrl = true } }, .press);
    try expectEncoded("\x1b[112;59;0;1;0;1_", .{ .codepoint = Key.f1 }, .press);
    try expectEncoded("\x1b[123;88;0;1;0;1_", .{ .codepoint = Key.f12 }, .press);
    try expectEncoded("\x1b[46;83;0;1;256;1_", .{ .codepoint = Key.delete }, .press);
    try expectEncoded("\x1b[13;28;13;1;256;1_", .{ .codepoint = Key.kp_enter }, .press);
    try expectEncoded("\x1b[9;15;9;1;16;1_", .{ .codepoint = Key.tab, .mods = .{ .shift = true } }, .press);
}

test "modifier keys" {
    try expectEncoded("\x1b[17;29;0;1;8;1_", .{ .codepoint = Key.left_control, .mods = .{ .ctrl = true } }, .press);
    try expectEncoded("\x1b[17;29;0;0;0;1_", .{ .codepoint = Key.left_control }, .release);
    try expectEncoded("\x1b[17;29;0;1;260;1_", .{ .codepoint = Key.right_control, .mods = .{ .ctrl = true } }, .press);
    try expectEncoded("\x1b[18;56;0;1;257;1_", .{ .codepoint = Key.right_alt, .mods = .{ .alt = true } }, .press);
    try expectEncoded("\x1b[16;54;0;1;16;1_", .{ .codepoint = Key.right_shift, .mods = .{ .shift = true } }, .press);
}

test "layout keys use the base layout position" {
    // ç on the physical c key
    try expectEncoded("\x1b[67;46;231;1;0;1_", .{ .codepoint = 231, .base_layout_codepoint = 'c', .text = "ç" }, .press);
    try expectEncoded("\x1b[67;46;231;0;0;1_", .{ .codepoint = 231, .base_layout_codepoint = 'c' }, .release);
    // AltGr+2 = ² on a German layout
    try expectEncoded("\x1b[50;3;178;1;0;1_", .{ .codepoint = 178, .base_layout_codepoint = '2', .text = "²" }, .press);
}

test "text without a key" {
    try expectEncoded("\x1b[0;0;55357;1;0;1_\x1b[0;0;56832;1;0;1_", .{ .codepoint = 0x1f600, .text = "😀" }, .press);
    try expectEncoded("\x1b[0;0;233;1;0;1_", .{ .codepoint = 233, .text = "é" }, .press);
    try expectEncoded("", .{ .codepoint = 233 }, .release);
    try expectEncoded("", .{ .codepoint = Key.iso_level_3_shift }, .press);
}

test "multi codepoint text" {
    try expectEncoded("\x1b[0;0;101;1;0;1_\x1b[0;0;769;1;0;1_", .{ .codepoint = Key.multicodepoint, .text = "e\u{301}" }, .press);
}

test "caps lock" {
    try expectEncoded("\x1b[65;30;65;0;128;1_", .{ .codepoint = 'a', .mods = .{ .caps_lock = true } }, .release);
}
