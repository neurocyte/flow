// wio event-loop + sokol_gfx rendering for the GUI renderer.
//
// Threading model:
//   - start() is called from the tui/actor thread; it clones the caller's
//     thespian PID and spawns the wio loop on a new thread. On macOS AppKit
//     insists on owning the process main thread, so there the loop is handed
//     to the main thread instead.
//   - The wio thread owns the wio.Window, runs the OS message pump, and
//     forwards events to either the tui (input) or the render actor (size,
//     refresh_rate). It does NOT touch the GL context, sokol, gpu, or the
//     D3D11 swapchain. Those all live on the render actor's thread.
//   - The render actor owns the GL/D3D context, sokol, gpu state, and the
//     paint loop. It ticks on a frame metronome at the screen refresh rate
//     and pulls the latest screen snapshot from screen_snap on each tick.
//   - updateScreen() can be called from any thread; it stashes a snapshot
//     under screen_mutex and sets screen_pending. The render actor reads
//     these on its next tick.

const std = @import("std");
const builtin = @import("builtin");
const wio = @import("wio");
const sg = @import("sokol").gfx;
const slog = @import("sokol").log;
const gpu = @import("gpu");
const thespian = @import("thespian");
const cbor = @import("cbor");
const vaxis = @import("vaxis");
const MouseEvent = @import("MouseEvent");
const uucode_utils = @import("uucode_utils");
const nerd_font_attributes = @import("nerd_font_attributes");
const z2d = @import("z2d");
const RGBA = @import("color").RGBA;

const input_translate = @import("input.zig");
const chord_key = @import("chord_key.zig");
const root = @import("soft_root").root;
const gui_config = @import("gui_config");
const Layer = @import("tuirenderer").Layer;

const D3D11Swapchain = if (builtin.os.tag == .windows) @import("d3d11_swapchain") else void;
const win32 = if (builtin.os.tag == .windows) @import("win32").everything else void;

const default_rasterizer: gpu.RasterizerBackend = switch (builtin.os.tag) {
    .windows => .dwrite,
    .macos => .truetype,
    else => .freetype,
};
const rasterizer_font: gpu.RasterizerFont = switch (builtin.os.tag) {
    .windows => .{ .dwrite = .{} },
    .macos => .{ .truetype = .{ .cell_size = .{ .x = 8, .y = 16 } } },
    else => .{ .freetype = .{} },
};

const uucode = uucode_utils.uucode;
const log = std.log.scoped(.wio_app);

const press: u8 = 1;
const repeat: u8 = 2;
const release: u8 = 3;

pub const CursorInfo = gpu.CursorInfo;
pub const CursorShape = gpu.CursorShape;
pub const SymbolRasterizer = gpu.SymbolRasterizer;

pub const LayerView = struct {
    id: Layer.Id,
    screen: *const vaxis.Screen,
    view: ?Layer.View = null,
    cursor: gpu.CursorInfo = .{},
    secondary_cursors: []const gpu.CursorInfo = &.{},
    transparent_bg: bool = false,
    background: ?u24 = null,
};

pub const TargetView = struct {
    src_index: u32,
    parent: u32,
    y: i32 = 0,
    x: i32 = 0,
    yoffset: i16 = 0,
    xoffset: i16 = 0,
    blend: Layer.Target.Blend = .src_over,
    alpha: u8 = 0xFF,
    dst_x_off: i32 = 0,
    dst_y_off: i32 = 0,
    dst_width: u16 = 0,
    dst_height: u16 = 0,
    z_index: i32 = 0,
    radius: u16 = 0,
    corners: Layer.Target.Corners = .all,
    shadow: ?Layer.Target.Shadow = null,
    fill: bool = false,
    dst_w: u16 = 0,
    dst_h: u16 = 0,
    clip: ?Layer.Frame = null,
};

const LayerSnapshot = struct {
    id: Layer.Id,
    cells: []gpu.Cell,
    codepoints: []u21,
    widths: []u8,
    emoji: []bool,
    width: u16,
    height: u16,
    cursors: []gpu.CursorInfo,
    transparent_bg: bool,
    background: ?u24,
    width_pix: u16,
    height_pix: u16,
};

const ScreenSnapshot = struct {
    layers: []LayerSnapshot,
    targets: []TargetView,
};

var screen_mutex: std.Io.Mutex = .init;
var screen_pending: std.atomic.Value(bool) = .init(false);
var screen_snap: ?ScreenSnapshot = null;
var screenshot_mutex: std.Io.Mutex = .init;
var screenshot_path: ?[]const u8 = null;
var screenshot_announce: ScreenshotAnnounce = .announce;
var screenshot_reply: ?ScreenshotReply = null;

pub const ScreenshotAnnounce = enum { announce, quiet };

pub const ScreenshotReply = struct {
    piid: thespian.piid,
    id: u64,

    fn send(self: ScreenshotReply, payload: anytype) void {
        const pid = thespian.pid.from_id(self.piid) orelse return;
        defer pid.deinit();
        pid.send(.{ "reply", self.id, payload }) catch {};
    }
};

const screenshot_chunk_size = 16 * 1024;
var tui_pid: thespian.pid = undefined;
var render_pid: ?thespian.pid = null;
var last_mods: input_translate.Mods = .{};
var wio_modifiers: wio.Modifiers = .{};
var held_buttons = input_translate.ButtonSet{};
var option_as_alt: std.atomic.Value(u8) = .init(@backingInt(gui_config.MacosOptionAsAlt.left));
var last_mouse: ?MouseEvent.Event = null;
var font_size_pt: u16 = 16;
var font_name_buf: [256]u8 = undefined;
var font_name_len: usize = 0;
var font_weight: u16 = 400;
var font_weight_bold_offset: u16 = 300;
var font_backend: gpu.RasterizerBackend = default_rasterizer;
var font_hinting: gpu.Hinting = .normal;
var block_and_line_symbols: gpu.SymbolRasterizer = .default;
var allow_color_glyphs: bool = true;
var font_line_height: u8 = 100;

// Resident glyph-atlas budget in bytes; pages are evicted (coldest first) to
// stay under it. `0` disables eviction.
var glyph_atlas_budget_bytes: usize = 96 << 20; // 96 MiB
var font_dirty: std.atomic.Value(bool) = .init(true);
var stop_requested: std.atomic.Value(bool) = .init(false);

// Background color (written from TUI thread, applied by wio thread on each paint).
// Stored as packed RGBA u32 to allow atomic reads/writes.
var background_color: std.atomic.Value(u32) = .init(RGBA.init(0, 255, 255, 255).to_u32()); // warning yellow, we should never see the default
var background_dirty: std.atomic.Value(bool) = .init(false);

var window_transparency: bool = false;
var initial_window_width: u16 = 0;
var initial_window_height: u16 = 0;
var background_opacity: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 0.5))); // f32 stored via u32 bitcast
var ignore_theme_alpha: std.atomic.Value(bool) = .init(true);
var opacity_dirty: std.atomic.Value(bool) = .init(false);

var dark_mode: std.atomic.Value(bool) = .init(true);
var dark_mode_dirty: std.atomic.Value(bool) = .init(true);

// Set by the wio thread after createWindow; read by the render actor.
var gui_window: ?*wio.Window = null;
// Created on the wio thread and used on the render actor thread.
var gl_context: ?wio.GlContext = null;

fn glLock() void {
    if (builtin.os.tag == .windows) return;
    const window = gui_window orelse return;
    const ctx = gl_context orelse return;
    window.glLockContext(ctx);
}

fn glUnlock() void {
    if (builtin.os.tag == .windows) return;
    const window = gui_window orelse return;
    const ctx = gl_context orelse return;
    window.glUnlockContext(ctx);
}

// Set by the render actor's shutdown handler; awaited by stop().
var render_shutdown_done: std.atomic.Value(bool) = .init(false);

var config_arena_instance: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator);
const config_arena = config_arena_instance.allocator();

// HiDPI scale factor (logical → physical pixels). Updated from wio .scale events.
// Only read/written on the wio thread after initialisation.
var dpi_scale: f32 = 1.0;
var display_refresh_rate_mhz: std.atomic.Value(u32) = .init(0);

// Window title (written from TUI thread, applied by wio thread)
var title_mutex: std.Io.Mutex = .init;
var title_buf: [512]u8 = undefined;
var title_len: usize = 0;
var title_dirty: std.atomic.Value(bool) = .init(false);

// Window class / app_id - read on wio thread during window creation
var window_class_buf: [256]u8 = undefined;
var window_class_len: usize = 0;

// Clipboard write (heap-allocated, transferred to wio thread)
var clipboard_mutex: std.Io.Mutex = .init;
var clipboard_write: ?[]u8 = null;
// Primary selection write, guarded by clipboard_mutex.
var primary_write: ?[]u8 = null;
// Windows and macOS have no primary selection, so the wio thread keeps one for flow.
const emulate_primary = switch (builtin.os.tag) {
    .windows, .macos => true,
    else => false,
};
var emulated_primary: ?[]u8 = null;

// Clipboard read requests
var clipboard_read_pending: std.atomic.Value(u32) = .init(0);
// Primary selection read requests
var primary_read_pending: std.atomic.Value(u32) = .init(0);

fn clipboardText(_: ?*anyopaque, text: []const u8) void {
    tui_pid.send(.{ "RDR", "paste_reply", "clipboard", text }) catch {};
}

fn primaryText(_: ?*anyopaque, text: []const u8) void {
    tui_pid.send(.{ "RDR", "paste_reply", "primary_selection", text }) catch {};
}

// Mouse cursor (stored as wio.Cursor tag value)
var pending_cursor: std.atomic.Value(u8) = .init(@backingInt(wio.Cursor.pointer));
var cursor_dirty: std.atomic.Value(bool) = .init(false);

// Window attention request
var attention_pending: std.atomic.Value(bool) = .init(false);

// Window mode
var current_mode: std.atomic.Value(u8) = .init(@backingInt(wio.WindowMode.normal));
var pending_mode: std.atomic.Value(u8) = .init(@backingInt(wio.WindowMode.normal));
var mode_dirty: std.atomic.Value(bool) = .init(false);

// Current font set — written and read only from the wio thread (after gpu.init).
var wio_font_set: gpu.FontSet = .{
    .cell_size = .{ .x = 8, .y = 16 },
    .underline_position = 0,
    .underline_thickness = 1,
    .faces = .{
        .{ .cell_size = .{ .x = 8, .y = 16 }, .backend = rasterizer_font },
        .{ .cell_size = .{ .x = 8, .y = 16 }, .backend = rasterizer_font },
        .{ .cell_size = .{ .x = 8, .y = 16 }, .backend = rasterizer_font },
        .{ .cell_size = .{ .x = 8, .y = 16 }, .backend = rasterizer_font },
    },
    .synth = .{ false, false, false, false },
};

/// On macOS the wio loop and thespian's ctx.run() trade places (because of
/// AppKit semantics).
pub const needs_main_thread = builtin.os.tag == .macos;

const main_thread_loop = struct {
    var ready: std.Io.Semaphore = .{};
    var finished: std.Io.Semaphore = .{};
    var cancelled: std.atomic.Value(bool) = .init(false);
};

pub fn run_main_thread() void {
    if (!needs_main_thread) return;
    const io = root.get_io();
    main_thread_loop.ready.waitUncancelable(io);
    if (main_thread_loop.cancelled.load(.acquire)) return;
    wioLoop();
    main_thread_loop.finished.post(io);
}

pub fn cancel_main_thread() void {
    if (!needs_main_thread) return;
    main_thread_loop.cancelled.store(true, .release);
    main_thread_loop.ready.post(root.get_io());
}

pub const LoopHandle = union(enum) {
    thread: std.Thread,
    main_thread,

    pub fn join(self: LoopHandle) void {
        switch (self) {
            .thread => |t| t.join(),
            .main_thread => main_thread_loop.finished.waitUncancelable(root.get_io()),
        }
    }
};

// ── Public API (called from tui thread) ───────────────────────────────────

pub fn start(render_pid_ref: ?thespian.pid_ref) !LoopHandle {
    tui_pid = thespian.self_pid().clone();
    if (render_pid) |*p| {
        p.deinit();
        render_pid = null;
    }
    if (render_pid_ref) |r| {
        render_pid = r.clone();
    } else {
        @panic("wio.app no renderer");
    }
    font_name_len = 0;
    window_class_len = 0;
    stop_requested.store(false, .release);
    loadConfig();
    const class = thespian.env.get().str("window-class");
    const copy_len = @min(class.len, window_class_buf.len);
    @memcpy(window_class_buf[0..copy_len], class[0..copy_len]);
    window_class_len = copy_len;
    if (needs_main_thread) {
        main_thread_loop.ready.post(root.get_io());
        return .main_thread;
    }
    return .{ .thread = try std.Thread.spawn(.{}, wioLoop, .{}) };
}

pub fn stop() void {
    stop_requested.store(true, .release);
    wio.cancelWait();
}

/// Called from the tui thread to push a new screen to the GPU thread.
pub fn updateScreen(
    layers: []const LayerView,
    targets: []const TargetView,
) void {
    std.debug.assert(layers.len >= 1);
    const allocator = root.get_init().gpa;

    var snapshot_layers = allocator.alloc(LayerSnapshot, layers.len) catch return;
    var built: usize = 0;
    errdefer {
        for (snapshot_layers[0..built]) |*ls| freeLayerSnapshot(allocator, ls);
        allocator.free(snapshot_layers);
    }

    for (layers, snapshot_layers, 0..) |*lv, *ls, idx| {
        ls.* = buildLayerSnapshot(allocator, lv, idx == 0) catch return;
        built += 1;
    }

    const snapshot_targets = allocator.alloc(TargetView, targets.len) catch return;
    @memcpy(snapshot_targets, targets);

    const io = root.get_io();
    screen_mutex.lockUncancelable(io);
    defer screen_mutex.unlock(io);

    var snap: ScreenSnapshot = .{
        .layers = snapshot_layers,
        .targets = snapshot_targets,
    };
    if (render_shutdown_done.load(.acquire)) return freeScreenSnapshot(allocator, &snap);

    if (screen_snap) |*old| freeScreenSnapshot(allocator, old);
    screen_snap = snap;

    screen_pending.store(true, .release);
    if (render_pid) |*rp| rp.send(.{ "tick", @as(usize, 0) }) catch {};
}

fn graphemeEmojiPresentation(g: []const u8) bool {
    if (g.len < 2) return false; // empty or single-byte ASCII: never emoji
    var it = (std.unicode.Utf8View.init(g) catch return false).iterator();
    const base = it.nextCodepoint() orelse return false;
    const base_default_emoji = uucode.get(.is_emoji_presentation, @intCast(base)) or
        uucode.get(.is_emoji_modifier_base, @intCast(base));
    if (uucode.get(.is_emoji_vs_base, @intCast(base))) {
        while (it.nextCodepoint()) |cp| switch (cp) {
            0xFE0E => return false, // VS15: explicit text presentation
            0xFE0F => return true, // VS16: explicit emoji presentation
            else => {},
        };
    }
    return base_default_emoji;
}

fn isPrivateUseCp(cp: u21) bool {
    return (cp >= 0xE000 and cp <= 0xF8FF) or
        (cp >= 0xF0000 and cp <= 0xFFFFD) or
        (cp >= 0x100000 and cp <= 0x10FFFD);
}

/// cell constrained symbols
fn isSymbol(cp: u21) bool {
    if (isPrivateUseCp(cp)) return true;
    if ((cp >= 0x2700 and cp <= 0x27BF) or (cp >= 0x1F100 and cp <= 0x1F1FF))
        return !uucode.get(.is_emoji_presentation, @intCast(cp));
    return switch (uucode.get(.general_category, @intCast(cp))) {
        .symbol_math, .symbol_currency, .symbol_modifier, .symbol_other => true,
        else => false,
    };
}

/// symbols that may grow into a trailing blank cell
fn isBlockSymbol(cp: u21) bool {
    if (isPrivateUseCp(cp)) return true;
    return (cp >= 0x2190 and cp <= 0x21FF) or // arrows
        (cp >= 0x2460 and cp <= 0x24FF) or // enclosed alphanumerics
        (cp >= 0x2600 and cp <= 0x26FF) or // miscellaneous symbols (incl. chess)
        (cp >= 0x2700 and cp <= 0x27BF) or // dingbats
        (cp >= 0x1F100 and cp <= 0x1F1FF) or // enclosed alphanumeric supplement
        (cp >= 0x1F300 and cp <= 0x1F5FF) or // misc symbols and pictographs
        (cp >= 0x1F600 and cp <= 0x1F64F) or // emoticons
        (cp >= 0x1F680 and cp <= 0x1F6FF); // transport and map symbols
}

/// Box drawing, block elements, legacy computing and Powerline glyphs
fn isGraphicsElement(cp: u21) bool {
    return (cp >= 0x2500 and cp <= 0x257F) or // box drawing
        (cp >= 0x2580 and cp <= 0x259F) or // block elements
        (cp >= 0x1FB00 and cp <= 0x1FBFF) or // legacy computing
        (cp >= 0x1CC00 and cp <= 0x1CEBF) or // legacy computing supplement
        (cp >= 0xE0B0 and cp <= 0xE0D7); // powerline
}

fn isSpaceLike(cp: u21) bool {
    return cp == ' ' or cp == 0x2002 or cp == 0;
}

const emoji_constraint: gpu.Constraint = .{
    .size = .fit,
    .align_horizontal = .center,
    .align_vertical = .center,
};

fn selectConstraint(cp: u21, emoji: bool) gpu.Constraint {
    if (emoji) return emoji_constraint;
    if (nerd_font_attributes.getConstraint(cp)) |c| return c;
    if (isSymbol(cp) or isBlockSymbol(cp)) return .{ .size = .fit };
    return .{};
}

fn symbolConstraintWidth(ls: *const LayerSnapshot, ci: usize) u2 {
    const cp = ls.codepoints[ci];
    if (!isBlockSymbol(cp)) return 1;
    const col = ci % ls.width;
    if (col + 1 >= ls.width) return 1; // last column on the row
    if (ci + 1 >= ls.codepoints.len) return 1;
    if (col >= 1) {
        const prev = ls.codepoints[ci - 1];
        if (isBlockSymbol(prev) and !isGraphicsElement(prev)) return 1;
    }
    if (isSpaceLike(ls.codepoints[ci + 1])) return 2;
    return 1;
}

fn buildLayerSnapshot(
    allocator: std.mem.Allocator,
    lv: *const LayerView,
    is_root: bool,
) std.mem.Allocator.Error!LayerSnapshot {
    const view = layerView(lv);
    const cell_count: usize = @as(usize, view.w) * @as(usize, view.h);
    const cells = try allocator.alloc(gpu.Cell, cell_count);
    errdefer allocator.free(cells);
    const codepoints = try allocator.alloc(u21, cell_count);
    errdefer allocator.free(codepoints);
    const widths = try allocator.alloc(u8, cell_count);
    errdefer allocator.free(widths);
    const emoji = try allocator.alloc(bool, cell_count);
    errdefer allocator.free(emoji);
    const cursors = try allocator.alloc(gpu.CursorInfo, lv.secondary_cursors.len + 1);
    @memcpy(cursors[0..lv.secondary_cursors.len], lv.secondary_cursors);
    cursors[lv.secondary_cursors.len] = lv.cursor;

    const opacity: f32 = @bitCast(background_opacity.load(.acquire));
    const ignore = ignore_theme_alpha.load(.acquire);
    const transparent = window_transparency;

    // Convert vaxis cells to gpu.Cell (colours only; glyph indices filled on GPU thread).
    for (0..view.h) |row| {
        const src_start = (@as(usize, view.y) + row) * lv.screen.width + view.x;
        const dst_start = row * view.w;
        const dst_end = dst_start + view.w;
        for (
            lv.screen.buf[src_start .. src_start + view.w],
            cells[dst_start..dst_end],
            codepoints[dst_start..dst_end],
            widths[dst_start..dst_end],
            emoji[dst_start..dst_end],
        ) |*vc, *gc, *cp, *wt, *em| convertCell(vc, gc, cp, wt, em, lv.transparent_bg, is_root, transparent, opacity, ignore);
    }

    // Set cursor width from it's cell
    for (cursors) |*cur| {
        if (cur.row < view.y or cur.row >= view.y + view.h or cur.col < view.x or cur.col >= view.x + view.w) {
            cur.vis = false;
            continue;
        }
        cur.row -= view.y;
        cur.col -= view.x;
        const idx = @as(usize, cur.row) * view.w + cur.col;
        cur.width = if (widths[idx] == 2) 2 else 1;
    }

    return .{
        .id = lv.id,
        .cells = cells,
        .codepoints = codepoints,
        .widths = widths,
        .emoji = emoji,
        .width = view.w,
        .height = view.h,
        .cursors = cursors,
        .transparent_bg = lv.transparent_bg,
        .background = if (lv.view == null) lv.background else null,
        .width_pix = lv.screen.width_pix,
        .height_pix = lv.screen.height_pix,
    };
}

fn layerView(lv: *const LayerView) Layer.View {
    const sw = lv.screen.width;
    const sh = lv.screen.height;
    const v = lv.view orelse return .{ .w = sw, .h = sh };
    const x = @min(v.x, sw);
    const y = @min(v.y, sh);
    return .{ .x = x, .y = y, .w = @min(v.w, sw - x), .h = @min(v.h, sh - y) };
}

fn convertCell(
    vc: *const vaxis.Cell,
    gc: *gpu.Cell,
    cp: *u21,
    wt: *u8,
    em: *bool,
    transparent_bg: bool,
    is_root: bool,
    transparent: bool,
    opacity: f32,
    ignore: bool,
) void {
    const ul_color: RGBA = switch (vc.style.ul) {
        .default => RGBA.init(0, 0, 0, 0),
        else => colorFromVaxis(vc.style.ul),
    };
    const face: u8 = (@as(u8, @intFromBool(vc.style.bold)) << 0) |
        (@as(u8, @intFromBool(vc.style.italic)) << 1);
    var bg = colorFromVaxis(if (vc.style.reverse) vc.style.fg else vc.style.bg);
    if (transparent) {
        if (!is_root and vc.default) {
            // empty non-root cells fully transparent
            bg.a = 0;
        } else {
            bg.a = effectiveAlphaU8(bg.a, opacity, ignore);
        }
    } else if (transparent_bg and !is_root and vc.default) {
        // A transparent_bg layer reveal what is behind the layer
        // instead of its fill.
        bg.a = 0;
    }
    // bg_transparent zeroes only the background *fill* in the shader.
    const flags: u8 = (if (vc.style.glyph_alpha_from_bg) gpu.flag_glyph_alpha_from_bg else 0) |
        (if (vc.style.bg_transparent) gpu.flag_bg_transparent else 0);
    gc.* = .{
        .glyph_index = 0,
        .background = bg,
        .foreground = colorFromVaxis(if (vc.style.reverse) vc.style.bg else vc.style.fg),
        .underline = ul_color,
        .ul_style = @backingInt(vc.style.ul_style),
        .strikethrough = if (vc.style.strikethrough) 1 else 0,
        .face = face,
        .flags = flags,
    };
    // Decode first codepoint from the grapheme cluster.
    const g = vc.char.grapheme;
    cp.* = if (g.len > 0) blk: {
        const seq_len = std.unicode.utf8ByteSequenceLength(g[0]) catch break :blk std.unicode.replacement_character;
        if (g.len < seq_len) break :blk std.unicode.replacement_character;
        break :blk std.unicode.utf8Decode(g[0..seq_len]) catch std.unicode.replacement_character;
    } else ' ';
    wt.* = vc.char.width;
    em.* = graphemeEmojiPresentation(g);
}

fn freeLayerSnapshot(allocator: std.mem.Allocator, ls: *LayerSnapshot) void {
    allocator.free(ls.cells);
    allocator.free(ls.codepoints);
    allocator.free(ls.widths);
    allocator.free(ls.emoji);
    allocator.free(ls.cursors);
}

fn freeScreenSnapshot(allocator: std.mem.Allocator, snap: *ScreenSnapshot) void {
    for (snap.layers) |*ls| freeLayerSnapshot(allocator, ls);
    allocator.free(snap.layers);
    allocator.free(snap.targets);
}

pub fn requestScreenshot(path: []const u8, announce: ScreenshotAnnounce) void {
    const allocator = root.get_init().gpa;
    const io = root.get_io();
    const path_ = allocator.dupe(u8, path) catch |e| return log.err("screenshot: {t}", .{e});
    screenshot_mutex.lockUncancelable(io);
    const prev = screenshot_path;
    screenshot_path = path_;
    screenshot_announce = announce;
    screenshot_mutex.unlock(io);
    if (prev) |p| allocator.free(p);
    requestRender();
}

pub fn requestScreenshotReply(reply: ScreenshotReply) void {
    const io = root.get_io();
    screenshot_mutex.lockUncancelable(io);
    const prev = screenshot_reply;
    screenshot_reply = reply;
    screenshot_mutex.unlock(io);
    if (prev) |p| p.send(.{ "error", .{ "exit", "screenshot replaced by a newer request" } });
    requestRender();
}

fn sendScreenshot(ctx: *RenderCtx, reply: ScreenshotReply) void {
    sendScreenshotChunks(ctx, reply) catch |e| {
        var buf: [64]u8 = undefined;
        const reason = std.fmt.bufPrint(&buf, "screenshot failed: {t}", .{e}) catch "screenshot failed";
        return reply.send(.{ "error", .{ "exit", reason } });
    };
    reply.send("ok");
}

fn sendScreenshotChunks(ctx: *RenderCtx, reply: ScreenshotReply) !void {
    const allocator = root.get_init().gpa;
    const pixels = try readbackRoot(ctx, allocator);
    defer allocator.free(pixels.data);
    var idx: usize = 0;
    var rest: []const u8 = std.mem.sliceAsBytes(pixels.data);
    while (rest.len > 0) : (idx += 1) {
        const chunk = rest[0..@min(rest.len, screenshot_chunk_size)];
        reply.send(.{ "screenshot", idx, cbor.Bytes.init(chunk) });
        rest = rest[chunk.len..];
    }
    reply.send(.{ "screenshot", idx, "done", "rgba8", pixels.width, pixels.height });
}

fn saveScreenshot(ctx: *RenderCtx) void {
    const allocator = root.get_init().gpa;
    const io = root.get_io();
    screenshot_mutex.lockUncancelable(io);
    const path_ = screenshot_path;
    const announce = screenshot_announce;
    const reply = screenshot_reply;
    screenshot_path = null;
    screenshot_reply = null;
    screenshot_mutex.unlock(io);
    if (reply) |r| sendScreenshot(ctx, r);
    const path = path_ orelse return;
    defer allocator.free(path);
    writeScreenshot(ctx, allocator, io, path) catch |e| return log.err("screenshot {s} failed: {t}", .{ path, e });
    if (announce == .announce) log.info("screenshot saved to {s}", .{path});
}

fn readbackRoot(ctx: *RenderCtx, allocator: std.mem.Allocator) !gpu.Pixels {
    const layer_id = ctx.root_layer orelse return error.NoFrame;
    const layer_state = ctx.layers.getPtr(layer_id) orelse return error.NoFrame;
    return gpu.readbackLayer(allocator, layer_state);
}

fn writeScreenshot(ctx: *RenderCtx, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const pixels = try readbackRoot(ctx, allocator);
    defer allocator.free(pixels.data);
    const surface: z2d.surface.ImageSurface(z2d.pixel.RGBA) = .{
        .width = pixels.width,
        .height = pixels.height,
        .buf = @ptrCast(pixels.data),
    };
    try z2d.png_exporter.writeToPNGFile(io, surface.asSurfaceInterface(), path, .{});
}

pub fn requestRender() void {
    screen_pending.store(true, .release);
    if (render_pid) |*rp| rp.send(.{ "tick", @as(usize, 0) }) catch {};
}

pub fn setFontSize(size_px: f32) void {
    font_size_pt = @intFromFloat(@max(4, size_px));
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn adjustFontSize(delta: f32) void {
    const new: f32 = @as(f32, @floatFromInt(font_size_pt)) + delta;
    setFontSize(new);
    log.info("font size {d}pt", .{font_size_pt});
}

pub fn resetFontSize() void {
    const default = comptime blk: {
        const field = std.meta.fieldInfo(gui_config, .fontsize);
        break :blk field.attrs.defaultValue(field.type).?;
    };
    setFontSize(@floatFromInt(default));
    log.info("font size {d}pt", .{font_size_pt});
}

pub fn setBackgroundOpacity(value: f32) void {
    const max_alpha: f32 = if (ignore_theme_alpha.load(.acquire)) 1.0 else 2.0;
    const o = std.math.clamp(value, 0.0, max_alpha);
    background_opacity.store(@bitCast(o), .release);
    saveConfig();
    opacity_dirty.store(true, .release);
    requestRender();
}

pub fn adjustBackgroundOpacity(delta: f32) void {
    const cur: f32 = @bitCast(background_opacity.load(.acquire));
    setBackgroundOpacity(cur + delta);
}

pub fn resetBackgroundOpacity() void {
    const default = comptime blk: {
        const field = std.meta.fieldInfo(gui_config, .gui_background_opacity);
        break :blk field.attrs.defaultValue(field.type).?;
    };
    setBackgroundOpacity(default);
}

pub fn toggleIgnoreThemeAlpha() void {
    const next = !ignore_theme_alpha.load(.acquire);
    ignore_theme_alpha.store(next, .release);
    saveConfig();
    opacity_dirty.store(true, .release);
    requestRender();
}

pub fn getBackgroundOpacity() f32 {
    return @bitCast(background_opacity.load(.acquire));
}

pub fn getIgnoreThemeAlpha() bool {
    return ignore_theme_alpha.load(.acquire);
}

pub fn resetFontFace() void {
    const default = comptime blk: {
        const field = std.meta.fieldInfo(gui_config, .fontface);
        break :blk field.attrs.defaultValue(field.type).?;
    };
    setFontFace(default);
}

pub fn setFontFace(name: []const u8) void {
    const copy_len = @min(name.len, font_name_buf.len);
    @memcpy(font_name_buf[0..copy_len], name[0..copy_len]);
    font_name_len = copy_len;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn setFontWeight(weight: u16) void {
    font_weight = weight;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn adjustFontWeight(delta: i32) void {
    const weight = nextFontWeight(delta) orelse {
        log.info("font weight {d} (no {s} weight available)", .{ font_weight, if (delta < 0) "lighter" else "heavier" });
        return;
    };
    setFontWeight(weight);
    log.info("font weight {d}", .{weight});
}

fn nextFontWeight(delta: i32) ?u16 {
    if (delta == 0) return null;
    const current = fontWeightFaces(font_weight);
    var weight: i32 = font_weight;
    while (true) {
        weight += delta;
        if (weight < 100 or weight > 900) return null;
        const faces = fontWeightFaces(@intCast(weight));
        if (current == null or faces == null or !std.mem.eql(u64, &faces.?, &current.?))
            return @intCast(weight);
    }
}

fn fontWeightFaces(weight: u16) ?[4]u64 {
    return gpu.fontSetId(font_backend, getFontName(), weight, font_weight_bold_offset);
}

pub fn getFontWeight() u16 {
    return font_weight;
}

pub fn setFontWeightBoldOffset(offset: u16) void {
    font_weight_bold_offset = offset;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn getFontWeightBoldOffset() u16 {
    return font_weight_bold_offset;
}

pub fn setRasterizerBackend(backend: gpu.RasterizerBackend) void {
    font_backend = backend;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn writeRuntimeInfo(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const window_backend = if (gui_window == null)
        "(not initialized)"
    else if (@hasDecl(wio.backend, "active"))
        @tagName(wio.backend.active)
    else
        @tagName(builtin.os.tag);
    try writer.print("window-backend: {s}\n", .{window_backend});
    try writer.print("graphics-backend: {t}\n", .{sg.queryBackend()});
    try gpu.writeRuntimeInfo(writer);
    if (builtin.os.tag == .windows) try D3D11Swapchain.writeRuntimeInfo(writer);
    try writer.print("rasterizer: {t}\n", .{font_backend});
    try writer.print("symbol-rasterizer: {t}\n", .{block_and_line_symbols});
    try writer.print("hinting: {t}\n", .{font_hinting});
    try writer.print("font: {s} {d}pt weight {d} line-height {d}%\n", .{ getFontName(), font_size_pt, font_weight, font_line_height });
    try gpu.writeFontFileInfo(writer, getFontName(), font_weight);
    try gpu.writeFallbackFontInfo(writer, font_backend);
    try writer.print("color-glyphs: {s}\n", .{if (allow_color_glyphs) "yes" else "no"});
    try writer.print("dpi-scale: {d}\n", .{dpi_scale});
    const refresh_rate = display_refresh_rate_mhz.load(.acquire);
    if (refresh_rate > 0)
        try writer.print("refresh-rate: {d:.3} Hz\n", .{@as(f64, @floatFromInt(refresh_rate)) / 1000})
    else
        try writer.writeAll("refresh-rate: (unknown)\n");
    try writer.print("background-opacity: {d}\n", .{getBackgroundOpacity()});
}

pub fn getRasterizerBackend() gpu.RasterizerBackend {
    return font_backend;
}

pub fn setHinting(h: gpu.Hinting) void {
    font_hinting = h;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn getHinting() gpu.Hinting {
    return font_hinting;
}

pub fn setSymbolRasterizer(sr: gpu.SymbolRasterizer) void {
    block_and_line_symbols = sr;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn getSymbolRasterizer() gpu.SymbolRasterizer {
    return block_and_line_symbols;
}

pub fn setAllowColorGlyphs(allow: bool) void {
    allow_color_glyphs = allow;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn getDpiScale() f32 {
    return dpi_scale;
}

pub fn getAllowColorGlyphs() bool {
    return allow_color_glyphs;
}

pub fn setLineHeight(pct: u8) void {
    font_line_height = pct;
    saveConfig();
    font_dirty.store(true, .release);
    requestRender();
}

pub fn getLineHeight() u8 {
    return font_line_height;
}

pub fn setWindowTitle(title: []const u8) void {
    const io = root.get_io();
    title_mutex.lockUncancelable(io);
    defer title_mutex.unlock(io);
    const copy_len = @min(title.len, title_buf.len);
    @memcpy(title_buf[0..copy_len], title[0..copy_len]);
    title_len = copy_len;
    title_dirty.store(true, .release);
    wio.cancelWait();
}

pub fn setClipboard(text: []const u8) void {
    const io = root.get_io();
    const allocator = root.get_init().gpa;
    const copy = allocator.dupe(u8, text) catch return;
    clipboard_mutex.lockUncancelable(io);
    defer clipboard_mutex.unlock(io);
    if (clipboard_write) |old| allocator.free(old);
    clipboard_write = copy;
    wio.cancelWait();
}

pub fn requestClipboard() void {
    _ = clipboard_read_pending.fetchAdd(1, .acq_rel);
    wio.cancelWait();
}

pub fn setPrimary(text: []const u8) void {
    const io = root.get_io();
    const allocator = root.get_init().gpa;
    const copy = allocator.dupe(u8, text) catch return;
    clipboard_mutex.lockUncancelable(io);
    defer clipboard_mutex.unlock(io);
    if (primary_write) |old| allocator.free(old);
    primary_write = copy;
    wio.cancelWait();
}

pub fn requestPrimary() void {
    _ = primary_read_pending.fetchAdd(1, .acq_rel);
    wio.cancelWait();
}

pub fn setMouseCursor(shape: vaxis.Mouse.Shape) void {
    const cursor: wio.Cursor = switch (shape) {
        .default => .default,
        .text => .text,
        .pointer => .pointer,
        .help => .help,
        .progress => .progress,
        .wait => .wait,
        .@"ew-resize" => .ew_resize,
        .@"ns-resize" => .ns_resize,
        .cell => .cell,
    };
    pending_cursor.store(@backingInt(cursor), .release);
    cursor_dirty.store(true, .release);
    wio.cancelWait();
}

pub fn getFontName() []const u8 {
    return if (font_name_len > 0) font_name_buf[0..font_name_len] else "monospace";
}

pub fn loadConfig() void {
    const conf, _ = root.read_config(gui_config, config_arena);
    root.write_config(conf, config_arena) catch
        log.err("failed to write gui config file", .{});
    font_size_pt = conf.fontsize;
    font_weight = if (conf.fontweight < 100) 400 else conf.fontweight; // fallback for old gui_config files
    font_weight_bold_offset = conf.fontweight_bold_offset;
    font_backend = conf.fontbackend;
    font_hinting = conf.fonthinting;
    font_line_height = if (conf.lineheight == 0) 100 else conf.lineheight;
    block_and_line_symbols = conf.block_and_line_symbols;
    allow_color_glyphs = conf.allow_color_glyphs;
    window_transparency = conf.gui_window_transparency;
    option_as_alt.store(@backingInt(conf.macos_option_as_alt), .release);
    initial_window_width = conf.initial_window_x;
    initial_window_height = conf.initial_window_y;
    background_opacity.store(@bitCast(std.math.clamp(conf.gui_background_opacity, 0.0, 1.0)), .release);
    ignore_theme_alpha.store(conf.gui_ignore_theme_alpha, .release);
    glyph_atlas_budget_bytes = @as(usize, conf.gui_glyph_atlas_budget_mb) << 20;
    gpu.setGlyphAtlasPageBytes(@as(usize, conf.gui_glyph_atlas_page_mb) << 20);
    const name = conf.fontface;
    const copy_len = @min(name.len, font_name_buf.len);
    @memcpy(font_name_buf[0..copy_len], name[0..copy_len]);
    font_name_len = copy_len;
}

pub fn reloadConfig() void {
    const conf, const conf_bufs = root.read_config(gui_config, config_arena);
    defer root.free_config(config_arena, conf_bufs);

    save_suppressed = true;
    defer save_suppressed = false;

    if (conf.fontsize != font_size_pt) setFontSize(@floatFromInt(conf.fontsize));
    const weight: u16 = if (conf.fontweight < 100) 400 else conf.fontweight;
    if (weight != font_weight) setFontWeight(weight);
    if (conf.fontweight_bold_offset != font_weight_bold_offset) setFontWeightBoldOffset(conf.fontweight_bold_offset);
    if (conf.fontbackend != font_backend) setRasterizerBackend(conf.fontbackend);
    if (conf.fonthinting != font_hinting) setHinting(conf.fonthinting);
    const line_height: u8 = if (conf.lineheight == 0) 100 else conf.lineheight;
    if (line_height != font_line_height) setLineHeight(line_height);
    if (conf.block_and_line_symbols != block_and_line_symbols) setSymbolRasterizer(conf.block_and_line_symbols);
    if (conf.allow_color_glyphs != allow_color_glyphs) setAllowColorGlyphs(conf.allow_color_glyphs);
    if (!std.mem.eql(u8, conf.fontface, font_name_buf[0..font_name_len])) setFontFace(conf.fontface);
    if (conf.gui_ignore_theme_alpha != ignore_theme_alpha.load(.acquire)) toggleIgnoreThemeAlpha();
    option_as_alt.store(@backingInt(conf.macos_option_as_alt), .release);
    if (conf.gui_background_opacity != getBackgroundOpacity()) setBackgroundOpacity(conf.gui_background_opacity);
    glyph_atlas_budget_bytes = @as(usize, conf.gui_glyph_atlas_budget_mb) << 20;
    gpu.setGlyphAtlasPageBytes(@as(usize, conf.gui_glyph_atlas_page_mb) << 20);
}

var save_suppressed: bool = false;

fn saveConfig() void {
    if (save_suppressed) return;
    var conf, _ = root.read_config(gui_config, config_arena);
    conf.fontsize = @truncate(font_size_pt);
    conf.fontweight = font_weight;
    conf.fontweight_bold_offset = font_weight_bold_offset;
    conf.fontbackend = font_backend;
    conf.fonthinting = font_hinting;
    conf.lineheight = font_line_height;
    conf.block_and_line_symbols = block_and_line_symbols;
    conf.allow_color_glyphs = allow_color_glyphs;
    conf.gui_background_opacity = @bitCast(background_opacity.load(.acquire));
    conf.gui_ignore_theme_alpha = ignore_theme_alpha.load(.acquire);
    conf.gui_glyph_atlas_budget_mb = @intCast(glyph_atlas_budget_bytes >> 20);
    conf.gui_glyph_atlas_page_mb = @intCast(gpu.getGlyphAtlasPageBytes() >> 20);
    conf.fontface = getFontName();
    root.write_config(conf, config_arena) catch
        log.err("failed to write gui config file", .{});
}

pub fn setBackground(color: RGBA) void {
    const color_u32: u32 = (@as(u32, color.r) << 24) | (@as(u32, color.g) << 16) | (@as(u32, color.b) << 8) | color.a;
    background_color.store(color_u32, .release);
    background_dirty.store(true, .release);
}

pub fn enableDarkMode(enabled: bool) void {
    dark_mode.store(enabled, .release);
    dark_mode_dirty.store(true, .release);
}

pub fn requestAttention() void {
    attention_pending.store(true, .release);
    wio.cancelWait();
}

pub fn toggleFullscreen() void {
    const now: wio.WindowMode = @fromBackingInt(@intCast(current_mode.load(.acquire)));
    const target: wio.WindowMode = if (now == .fullscreen) .normal else .fullscreen;
    pending_mode.store(@backingInt(target), .release);
    mode_dirty.store(true, .release);
    wio.cancelWait();
}

// ── Internal helpers (wio thread only) ────────────────────────────────────

const Pixel = struct {
    x: i32,
    y: i32,
};

/// Build a MouseEvent.Event and forward it to the renderer
fn sendMouse(mouse_type: MouseEvent.Type, button: MouseEvent.Button, pos: wio.Position, mods: MouseEvent.Modifiers) void {
    const p = scaledPixel(pos);
    const event: MouseEvent.Event = .{ mouse_type, button, .{ .x = p.x, .y = p.y }, mods };
    last_mouse = event;
    tui_pid.send(.{ "RDR", event }) catch {};
}

fn sendScroll(axis: MouseEvent.Scroll.Axis, e: wio.Event.Scroll, pos: wio.Position) void {
    if (e.delta == 0 and e.phase != .stop) return;
    const p = scaledPixel(pos);
    var input: MouseEvent.Scroll.Input = .{
        .coord = .{ .x = p.x, .y = p.y },
        .mods = mouseMods(e.modifiers),
        .source = switch (e.source) {
            .unknown => .unknown,
            .wheel => .wheel,
            .finger => .finger,
            .continuous => .continuous,
        },
        .phase = switch (e.phase) {
            .move => .move,
            .stop => .stop,
            .momentum => .momentum,
        },
        .axis = axis,
        .unit = switch (e.unit) {
            .steps => .steps,
            .pixels => .pixels,
        },
    };
    switch (axis) {
        .x => input.delta.x = e.delta,
        .y => input.delta.y = e.delta,
    }
    tui_pid.send(.{ "RDR", "scroll_input", input }) catch {};
}

/// Repost the last mouse event if the held modifier keys changed it
fn repostMouse(held: input_translate.ButtonSet) void {
    const last = last_mouse orelse return;
    const mods: MouseEvent.Modifiers = .{
        .shift = held.has(.left_shift) or held.has(.right_shift),
        .alt = held.has(.left_alt) or held.has(.right_alt),
        .ctrl = held.has(.left_control) or held.has(.right_control),
        .super = held.has(.left_gui) or held.has(.right_gui),
    };
    if (last[3] == mods) return;
    const event: MouseEvent.Event = if (input_translate.heldMouseButtonId(held)) |mb_id|
        .{ .drag, @fromBackingInt(@intCast(mb_id)), last[2], mods }
    else
        .{ .motion, .none, last[2], mods };
    last_mouse = event;
    tui_pid.send(.{ "RDR", event }) catch {};
}

/// An event's keyboard modifiers
fn mouseMods(modifiers: wio.Modifiers) MouseEvent.Modifiers {
    const m = input_translate.fromWioModifiers(modifiers);
    return .{ .shift = m.shift, .alt = m.alt, .ctrl = m.ctrl, .super = m.super };
}

/// The pointer position in window pixels
fn scaledPixel(pos: wio.Position) Pixel {
    // win32 backend reports mouse coords in physical pixels
    // wayland and x11 backends report logical pixels
    const x: i32 = if (builtin.os.tag == .windows)
        @intCast(pos.x)
    else
        @intFromFloat(@as(f32, @floatFromInt(pos.x)) * dpi_scale);
    const y: i32 = if (builtin.os.tag == .windows)
        @intCast(pos.y)
    else
        @intFromFloat(@as(f32, @floatFromInt(pos.y)) * dpi_scale);
    return .{ .x = x, .y = y };
}

// Reload wio_font_set from current settings.  Called only from the render
// actor's thread (sg/gpu state is owned by the render actor).
fn reloadFont() void {
    const name = if (font_name_len > 0) font_name_buf[0..font_name_len] else "monospace";
    const size_physical: u16 = @intFromFloat(@round(@as(f32, @floatFromInt(font_size_pt)) * (4.0 / 3.0) * dpi_scale));
    gpu.setRasterizerBackend(font_backend);
    gpu.setHinting(font_hinting);
    gpu.setSymbolRasterizer(block_and_line_symbols);
    gpu.setAllowColorGlyphs(allow_color_glyphs);
    const set = gpu.loadFontSet(.{
        .name = name,
        .size_px = @max(size_physical, 4),
        .weight = font_weight,
        .bold_offset = font_weight_bold_offset,
        .line_height_pct = font_line_height,
    }) catch |e| {
        log.err("failed to load font '{s}' ({s}): {}", .{ name, @tagName(font_backend), e });
        return;
    };
    wio_font_set = set;
}

fn colorFromVaxis(color: vaxis.Cell.Color) RGBA {
    return switch (color) {
        .default => gpu.getBackground(),
        .index => |idx| .from_u24(@import("xterm").colors[idx]),
        .rgb => |rgb| .from_u8s(rgb),
    };
}

fn applyOpacity(theme_a: f32, opacity: f32) f32 {
    const o = std.math.clamp(opacity, 0.0, 2.0);
    return if (o <= 1.0)
        theme_a * o
    else
        theme_a + (1.0 - theme_a) * (o - 1.0);
}

fn layerBackground(color: u24) RGBA {
    const a: u8 = if (window_transparency)
        effectiveAlphaU8(0xFF, @bitCast(background_opacity.load(.acquire)), ignore_theme_alpha.load(.acquire))
    else
        0xFF;
    return .init(@truncate(color >> 16), @truncate(color >> 8), @truncate(color), a);
}

fn effectiveAlphaU8(theme_a_u8: u8, opacity: f32, ignore: bool) u8 {
    const a: f32 = if (ignore)
        std.math.clamp(opacity, 0.0, 1.0)
    else
        applyOpacity(@as(f32, @floatFromInt(theme_a_u8)) / 255.0, opacity);
    return @intFromFloat(@round(a * 255.0));
}

// ── wio main loop (runs on dedicated thread) ──────────────────────────────
//
// Only the OS message pump runs here. GL/D3D/sg/gpu/paint all live on the
// render actor's thread. This thread forwards size_physical/refresh_rate to
// the render actor and input/focus/etc. to tui.

// A printable key with no ctrl/alt held produces text, so wio reports it as a
// .char with the active layout applied. With a modifier held there is no .char
// and the button event carries the key itself.
fn isCharacterKey(base_cp: u21, mods: input_translate.Mods) bool {
    if (mods.alt or mods.ctrl) return false;
    // macOS sends no .char for cmd keys
    if (builtin.os.tag == .macos and mods.super) return false;
    const ascii = std.math.cast(u8, base_cp) orelse return false;
    return std.ascii.isPrint(ascii);
}

// Keypad keys produce a .char only when num lock is on, and wio does not
// report the num lock state, so they too wait for the .char that may follow.
fn isDeferredKey(base_cp: u21, mods: input_translate.Mods) bool {
    if (isCharacterKey(base_cp, mods)) return true;
    return !mods.alt and !mods.ctrl and input_translate.isKeypadTextKey(base_cp);
}

// The key of a chord on a text key, from the layout characters of the event.
// Other keys (arrows, function keys) keep their own codepoint.
fn chordKey(e: wio.Button.Event, base_cp: u21, mods: input_translate.Mods) chord_key.Key {
    const physical_shifted = input_translate.codepointFromButton(e.button, .{ .shift = true }) orelse base_cp;
    const key = if (isCharacterKey(base_cp, .{}))
        chord_key.chord_key(e.char, e.shifted_char, base_cp, physical_shifted)
    else
        chord_key.Key{ .codepoint = base_cp, .shifted = physical_shifted };
    return .{ .codepoint = key.codepoint, .shifted = if (mods.shift) key.shifted else key.codepoint };
}

// The kitty base layout key applies only to text keys, and the ISO key has no US PC-101 position.
fn baseLayoutCodepoint(btn: wio.Button) u21 {
    if (btn == .iso_backslash) return 0;
    const cp = input_translate.codepointFromButton(btn, .{}) orelse return 0;
    return if (isCharacterKey(cp, .{})) cp else 0;
}

/// Forward the system light/dark preference to the tui.
fn sendColorScheme(scheme: wio.ColorScheme) void {
    tui_pid.send(.{ "color_scheme", scheme }) catch {};
}

// Correlates wio's layout-composed .char events with the physical button that
// produced them. A .char carries no button of its own, but every backend pushes
// the button event first, so the most recently deferred press/repeat is its
// source. Remembering that pairing lets .button_release report the composed
// codepoint (ö) instead of the bare PC-101 scancode letter (o).
// Keypad keys are deferred the same way, but keep their own key and carry the
// .char as text. A keypad key with no .char (num lock off) is flushed as its
// navigation key before the next button event or at the end of the batch.
const ComposedKeys = struct {
    pending: ?wio.Button = null,
    pending_kind: u8 = press,
    pending_mods: input_translate.Mods = .{},
    // A chord keeps its key and takes the .char that follows as its text.
    pending_chord: ?chord_key.Key = null,
    held: std.EnumMap(wio.Button, chord_key.Key) = .{},

    // A key whose event we deferred to the .char that follows.
    fn defer_to_char(self: *@This(), btn: wio.Button, kind: u8, mods: input_translate.Mods) void {
        self.flush();
        self.pending = btn;
        self.pending_kind = kind;
        self.pending_mods = mods;
    }

    fn defer_chord(self: *@This(), btn: wio.Button, kind: u8, mods: input_translate.Mods, key: chord_key.Key) void {
        self.defer_to_char(btn, kind, mods);
        self.pending_chord = key;
    }

    fn clear(self: *@This()) void {
        self.pending = null;
        self.pending_kind = press;
        self.pending_chord = null;
    }

    fn pending_keypad(self: *const @This()) ?u21 {
        const btn = self.pending orelse return null;
        const cp = input_translate.codepointFromButton(btn, .{}) orelse return null;
        return if (input_translate.isKeypadTextKey(cp)) cp else null;
    }

    // Send the pending button for this .char. The button's own codepoint is
    // its PC-101 position, which is exactly the kitty base layout key.
    fn claim(self: *@This(), cp: u21, mods: input_translate.Mods) void {
        defer self.clear();
        if (self.pending_chord) |key| {
            const btn = self.pending.?;
            self.held.put(btn, key);
            const text_cp: u21 = if (cp >= 0x20 and cp != 0x7f) cp else 0;
            sendKeyText(self.pending_kind, key.codepoint, key.shifted, text_cp, baseLayoutCodepoint(btn), self.pending_mods);
            return;
        }
        if (self.pending_keypad()) |kp| {
            self.held.put(self.pending.?, .{ .codepoint = kp, .shifted = kp });
            sendKeyText(self.pending_kind, kp, kp, cp, 0, mods);
            return;
        }
        var base_layout: u21 = 0;
        if (self.pending) |btn| {
            self.held.put(btn, .{ .codepoint = cp, .shifted = cp });
            base_layout = baseLayoutCodepoint(btn);
        }
        sendKey(self.pending_kind, cp, cp, base_layout, mods);
    }

    // Send a pending chord or keypad key that got no .char.
    fn flush(self: *@This()) void {
        if (self.pending_chord) |key| {
            const btn = self.pending.?;
            defer self.clear();
            self.held.put(btn, key);
            sendKey(self.pending_kind, key.codepoint, key.shifted, baseLayoutCodepoint(btn), self.pending_mods);
            return;
        }
        const kp = self.pending_keypad() orelse return;
        defer self.clear();
        const nav = input_translate.keypadNavCodepoint(kp);
        self.held.put(self.pending.?, .{ .codepoint = nav, .shifted = nav });
        sendKey(self.pending_kind, nav, nav, 0, self.pending_mods);
    }

    fn release_key(self: *@This(), btn: wio.Button) ?chord_key.Key {
        return self.held.fetchRemove(btn);
    }
};

fn wioLoop() void {
    const io = root.get_io();
    const allocator = root.get_init().gpa;

    if (builtin.os.tag == .windows) {
        // force PerMonitorV2 DPI awareness regardless of manifest
        _ = win32.SetProcessDpiAwarenessContext(win32.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }

    var event_queue: wio.EventQueue = .empty;

    wio.init(.{
        .allocator = allocator,
        .io = io,
        .eventFn = wioEventFn,
    }) catch |e| {
        log.err("wio.init failed: {s}", .{@errorName(e)});
        if (render_pid) |*rp| rp.send(.{"shutdown"}) catch {};
        tui_pid.send(.{"quit"}) catch {};
        return;
    };
    defer wio.deinit();
    defer event_queue.deinit();

    var window = wio.Window.create(.{
        .event_fn_data = &event_queue,
        .title = "flow",
        .app_id = if (window_class_len > 0) window_class_buf[0..window_class_len] else "flow-control",
        .size = .{ .width = initial_window_width, .height = initial_window_height },
        .scale = 1.0,
        .gl_options = if (builtin.os.tag == .windows) null else gl_options(),
        .transparent = window_transparency,
    }) catch |e| {
        log.err("wio.Window.create failed: {s}", .{@errorName(e)});
        if (render_pid) |*rp| rp.send(.{"shutdown"}) catch {};
        tui_pid.send(.{"quit"}) catch {};
        return;
    };
    defer window.destroy();
    defer if (emulated_primary) |text| allocator.free(text);

    if (builtin.os.tag == .windows) {
        // FIXME: wio uses a different zigwin32 instance
        const hwnd: win32.HWND = @ptrCast(window.backend.window);
        applyWindowIcons(hwnd);
    }

    gui_window = &window;

    // Printable keys are delivered via .char, so text input must already be on
    // before the first keystroke can arrive. .focused normally turns it on, but
    // enable it up front too so nothing is dropped if a key lands first.
    window.enableTextInput(.{});

    // Initial wio events (scale, size_physical, refresh_rate) are queued
    // synchronously during createWindow. Forward them to the render actor so
    // it has the correct initial state. The render actor will handle font
    // load + GPU init in its window_ready handler.
    var initial_size: wio.Size = .{ .width = initial_window_width, .height = initial_window_height };
    while (event_queue.pop()) |event| {
        switch (event) {
            .modifiers => |m| wio_modifiers = m,
            .scale => |s| dpi_scale = s,
            .size_physical => |sz| initial_size = sz,
            .refresh_rate => |r| {
                display_refresh_rate_mhz.store(r, .release);
                if (render_pid) |*rp| rp.send(.{ "refresh_rate", r }) catch {};
            },
            .color_scheme => |scheme| sendColorScheme(scheme),
            else => {},
        }
    }

    // The GL context is created here rather than on the render actor thread
    // because on macOS creating has to happen the main thread.
    if (builtin.os.tag != .windows) {
        gl_context = window.glCreateContext(.{ .options = gl_options() }) catch |e| {
            log.err("wio.glCreateContext failed: {s}", .{@errorName(e)});
            tui_pid.send(.{"quit"}) catch {};
            return;
        };
    }

    if (render_pid) |*rp| rp.send(.{
        "window_ready",
        @as(u32, @intCast(initial_size.width)),
        @as(u32, @intCast(initial_size.height)),
    }) catch {};

    var composed = ComposedKeys{};
    var window_visible = true;
    var mouse_pos: wio.Position = .{ .x = 0, .y = 0 };
    var running = true;

    while (running) {
        wio.wait(.{});
        if (stop_requested.load(.acquire)) break;

        while (event_queue.pop()) |event| {
            switch (event) {
                .modifiers => |m| {
                    wio_modifiers = m;
                },
                .close => {
                    running = false;
                },
                .scale => |s| {
                    dpi_scale = s;
                    font_dirty.store(true, .release);
                },
                .color_scheme => |scheme| {
                    sendColorScheme(scheme);
                },
                .refresh_rate => |r| {
                    display_refresh_rate_mhz.store(r, .release);
                    if (render_pid) |*rp| rp.send(.{ "refresh_rate", r }) catch {};
                },
                .mode => |m| {
                    current_mode.store(@backingInt(m), .release);
                },
                .size_physical => {
                    // Handled by onWioEventSync - runs inline from the
                    // wndproc so it works during Win32 modal pumps too.
                },
                .button_press => |e| {
                    const btn = e.button;
                    composed.flush();
                    held_buttons.press(btn);
                    const mods = syncModifiers(e.modifiers, btn);
                    if (input_translate.mouseButtonId(btn)) |mb_id| {
                        sendMouse(.press, @fromBackingInt(@intCast(mb_id)), mouse_pos, mouseMods(e.modifiers));
                    } else {
                        if (input_translate.codepointFromButton(btn, .{})) |base_cp| {
                            // Character keys are handled by .char unless modifiers are held.
                            if (isDeferredKey(base_cp, mods)) {
                                composed.defer_to_char(btn, press, mods);
                                continue;
                            }
                            composed.defer_chord(btn, press, mods, chordKey(e, base_cp, mods));
                        } else {
                            if (input_translate.modifierCodepoint(btn)) |mod_cp| {
                                sendKey(press, mod_cp, mod_cp, 0, mods);
                                repostMouse(held_buttons);
                            }
                        }
                    }
                },
                .button_repeat => |e| {
                    const btn = e.button;
                    composed.flush();
                    const mods = syncModifiers(e.modifiers, btn);
                    if (input_translate.mouseButtonId(btn) == null) {
                        if (input_translate.codepointFromButton(btn, .{})) |base_cp| {
                            // Every backend also emits .char for repeats, so
                            // defer to it exactly as .button_press does.
                            if (isDeferredKey(base_cp, mods)) {
                                composed.defer_to_char(btn, repeat, mods);
                                continue;
                            }
                            composed.defer_chord(btn, repeat, mods, chordKey(e, base_cp, mods));
                        }
                    }
                },
                .button_release => |e| {
                    const btn = e.button;
                    composed.flush();
                    held_buttons.release(btn);
                    const mods = syncModifiers(e.modifiers, btn);
                    if (input_translate.mouseButtonId(btn)) |mb_id| {
                        sendMouse(.release, @fromBackingInt(@intCast(mb_id)), mouse_pos, mouseMods(e.modifiers));
                    } else {
                        if (composed.release_key(btn)) |key| {
                            // Report the key that the press sent, so press and
                            // release agree on layout-dependent keys.
                            sendKey(release, key.codepoint, key.shifted, baseLayoutCodepoint(btn), mods);
                        } else if (input_translate.codepointFromButton(btn, .{})) |base_cp| {
                            const key = chordKey(e, base_cp, mods);
                            sendKey(release, key.codepoint, key.shifted, baseLayoutCodepoint(btn), mods);
                        } else if (input_translate.modifierCodepoint(btn)) |mod_cp| {
                            sendKey(release, mod_cp, mod_cp, 0, mods);
                            repostMouse(held_buttons);
                        }
                    }
                },
                .char => |cp| {
                    composed.claim(cp, syncModifiers(wio_modifiers, null));
                },
                .mouse => |e| {
                    mouse_pos = e.position;
                    if (input_translate.heldMouseButtonId(held_buttons)) |mb_id| {
                        sendMouse(.drag, @fromBackingInt(@intCast(mb_id)), e.position, mouseMods(e.modifiers));
                    } else {
                        sendMouse(.motion, .none, e.position, mouseMods(e.modifiers));
                    }
                },
                .scroll_vertical => |e| sendScroll(.y, e, mouse_pos),
                .scroll_horizontal => |e| sendScroll(.x, e, mouse_pos),
                .focused => {
                    window.enableTextInput(.{});
                    tui_pid.send(.{"focus_in"}) catch {};
                    if (render_pid) |*rp| rp.send(.{"focus_in"}) catch {};
                },
                .unfocused => {
                    last_mouse = null;
                    window.disableTextInput();
                    tui_pid.send(.{"focus_out"}) catch {};
                    if (render_pid) |*rp| rp.send(.{"focus_out"}) catch {};
                },
                .draw => {
                    // Requesting a render here would break tui sleep/idle
                },
                .visible, .hidden => |_, tag| {
                    const now_visible = tag == .visible;
                    if (now_visible != window_visible) {
                        window_visible = now_visible;
                        if (render_pid) |*rp| rp.send(.{ "visible", now_visible }) catch {};
                        if (now_visible) tui_pid.send(.{"render"}) catch {};
                    }
                },
                .position => {
                    // TODO: save/restore window position
                },
                .mouse_leave => {
                    last_mouse = null;
                },
                .size_logical => {
                    // ignored
                },
                else => {
                    std.log.debug("wio unhandled event: {}", .{event});
                },
            }
        }

        composed.flush();
        _ = syncModifiers(wio_modifiers, null);

        // Apply pending cross-thread requests from the TUI thread.
        if (title_dirty.swap(false, .acq_rel)) {
            title_mutex.lockUncancelable(io);
            const t = title_buf[0..title_len];
            title_mutex.unlock(io);
            window.setTitle(t);
        }
        {
            clipboard_mutex.lockUncancelable(io);
            const pending = clipboard_write;
            clipboard_write = null;
            clipboard_mutex.unlock(io);
            if (pending) |text| {
                defer allocator.free(text);
                window.setClipboardText(text);
            }
        }
        for (0..clipboard_read_pending.swap(0, .acq_rel)) |_|
            window.getClipboardText(.{ .function = clipboardText, .data = null });
        {
            clipboard_mutex.lockUncancelable(io);
            const pending = primary_write;
            primary_write = null;
            clipboard_mutex.unlock(io);
            if (pending) |text| {
                if (emulate_primary) {
                    if (emulated_primary) |old| allocator.free(old);
                    emulated_primary = text;
                } else {
                    defer allocator.free(text);
                    window.setPrimaryText(text);
                }
            }
        }
        for (0..primary_read_pending.swap(0, .acq_rel)) |_| {
            if (emulate_primary)
                primaryText(null, emulated_primary orelse "")
            else
                window.getPrimaryText(.{ .function = primaryText, .data = null });
        }
        if (cursor_dirty.swap(false, .acq_rel)) {
            window.setCursor(@fromBackingInt(@intCast(pending_cursor.load(.acquire))));
        }
        if (attention_pending.swap(false, .acq_rel)) {
            window.requestAttention();
        }
        if (mode_dirty.swap(false, .acq_rel)) {
            window.setMode(@fromBackingInt(@intCast(pending_mode.load(.acquire))));
        }
    }

    if (render_pid) |*rp| rp.send(.{"shutdown"}) catch {};
    while (!render_shutdown_done.load(.acquire)) {
        std.atomic.spinLoopHint();
        std.Thread.yield() catch break;
    }
    if (gl_context) |ctx| {
        ctx.destroy();
        gl_context = null;
    }

    tui_pid.send(.{"quit"}) catch {};
}

fn gl_options() wio.GlOptions {
    // macOS honours the requested version strictly
    const macos = builtin.os.tag == .macos;
    return .{
        .major_version = if (macos) 4 else 3,
        .minor_version = if (macos) 1 else 3,
        .profile = .core,
        .forward_compatible = true,
    };
}

// Synchronous wio event hook
fn wioEventFn(data: ?*anyopaque, event: wio.Event) void {
    switch (event) {
        .size_physical => |sz| {
            if (render_pid) |*rp| rp.send(.{
                "resize",
                @as(u32, @intCast(sz.width)),
                @as(u32, @intCast(sz.height)),
            }) catch {};
        },
        else => {},
    }
    wio.EventQueue.eventFn(data, event);
}

// ── Render actor worker functions (run on the render actor's thread) ──────
//
// The render actor calls these from its message handlers. The wio thread
// must not touch any state set up here.

const RenderCtx = struct {
    state: gpu.WindowState,
    swapchain: if (builtin.os.tag == .windows) D3D11Swapchain else void,
    hwnd: if (builtin.os.tag == .windows) win32.HWND else void,
    win_size: wio.Size,
    target_size: wio.Size,
    cell_width: u16,
    cell_height: u16,
    layers: std.AutoHashMapUnmanaged(Layer.Id, gpu.LayerGpuState) = .empty,
    frame_counter: u64 = 0,
    focused: bool,
    root_layer: ?Layer.Id = null,
};

const layer_gc_grace_frames: u64 = 60;

var render_ctx: ?RenderCtx = null;

pub fn renderActorWindowReady(initial_w: u32, initial_h: u32, focused: bool) void {
    const allocator = root.get_init().gpa;
    const window = gui_window orelse {
        log.err("renderActorWindowReady: gui_window is null", .{});
        tui_pid.send(.{"quit"}) catch {};
        return;
    };

    if (builtin.os.tag != .windows) {
        const ctx = gl_context orelse {
            log.err("renderActorWindowReady: no gl context", .{});
            tui_pid.send(.{"quit"}) catch {};
            return;
        };
        window.glMakeContextCurrent(ctx);

        // Disable EGL vsync throttling so eglSwapBuffers() returns immediately.
        // Without this, eglSwapBuffers() blocks waiting for a frame callback
        // from the compositor. Compositors do not send frame callbacks for
        // surfaces on background virtual desktops, so any paint while the
        // window is hidden causes eglSwapBuffers() to stall indefinitely.
        window.glSwapInterval(0);
    }

    const hwnd: if (builtin.os.tag == .windows) win32.HWND else void =
        if (builtin.os.tag == .windows) @ptrCast(window.backend.window) else {};

    var swapchain: if (builtin.os.tag == .windows) D3D11Swapchain else void = undefined;
    if (builtin.os.tag == .windows) {
        swapchain = D3D11Swapchain.init(hwnd, @intCast(@max(1, initial_w)), @intCast(@max(1, initial_h)), window_transparency) catch |e| {
            log.err("d3d11_swapchain.init failed: {s}", .{@errorName(e)});
            tui_pid.send(.{"quit"}) catch {};
            return;
        };
    }

    const sg_env: sg.Environment = if (builtin.os.tag == .windows) .{
        .defaults = .{ .color_format = .RGBA8, .depth_format = .NONE, .sample_count = 1 },
        .d3d11 = .{ .device = swapchain.device, .device_context = swapchain.context },
    } else .{};

    sg.setup(.{
        .logger = .{ .func = slog.func },
        .environment = sg_env,
    });

    gpu.init(allocator) catch |e| {
        log.err("gpu.init failed: {s}", .{@errorName(e)});
        sg.shutdown();
        tui_pid.send(.{"quit"}) catch {};
        return;
    };
    gpu.setTransparent(window_transparency);

    const initial_size: wio.Size = .{ .width = @intCast(initial_w), .height = @intCast(initial_h) };
    render_ctx = .{
        .state = gpu.WindowState.init(allocator),
        .swapchain = swapchain,
        .hwnd = hwnd,
        .win_size = initial_size,
        .target_size = initial_size,
        .cell_width = 80,
        .cell_height = 24,
        .focused = focused,
    };

    reloadFont();
    sendResize(initial_size, &render_ctx.?.state, &render_ctx.?.cell_width, &render_ctx.?.cell_height);
    tui_pid.send(.{ "RDR", "WindowCreated", @as(usize, 0) }) catch {};
}

pub fn renderActorResize(w: u32, h: u32) void {
    if (render_ctx) |*ctx| {
        const new_size: wio.Size = .{ .width = @intCast(w), .height = @intCast(h) };
        if (new_size.width == ctx.target_size.width and new_size.height == ctx.target_size.height) return;
        ctx.target_size = new_size;
        sendResize(new_size, &ctx.state, &ctx.cell_width, &ctx.cell_height);
    }
}

pub fn renderActorTick(focused: bool, visible: bool) void {
    const ctx = if (render_ctx) |*c| c else return;
    const allocator = root.get_init().gpa;
    const io = root.get_io();

    glLock();
    defer glUnlock();
    defer saveScreenshot(ctx);

    // On Windows the wio thread can be parked inside DefWindowProc's modal
    // resize/move loop, so the ("resize", w, h) message from the wio thread
    // doesn't arrive until the user releases the mouse. Poll the live client
    // rect directly so we keep repainting during the drag.
    if (builtin.os.tag == .windows) {
        var rect: win32.RECT = undefined;
        if (win32.GetClientRect(ctx.hwnd, &rect) != 0) {
            const w: u16 = @intCast(@max(1, rect.right - rect.left));
            const h: u16 = @intCast(@max(1, rect.bottom - rect.top));
            ctx.target_size = .{ .width = w, .height = h };
        }
    }

    // Resize the swapchain (Win32) and WindowState if the target changed.
    if (ctx.target_size.width != ctx.win_size.width or ctx.target_size.height != ctx.win_size.height) {
        ctx.win_size = ctx.target_size;
        if (builtin.os.tag == .windows) {
            ctx.swapchain.resize(@intCast(ctx.win_size.width), @intCast(ctx.win_size.height)) catch |e| {
                log.err("swapchain.resize failed: {s}", .{@errorName(e)});
            };
        }
        sendResize(ctx.win_size, &ctx.state, &ctx.cell_width, &ctx.cell_height);
    }

    // Reload font if settings changed (font_dirty set from any thread).
    if (font_dirty.swap(false, .acq_rel)) {
        reloadFont();
        gpu.invalidateGlyphCache(&ctx.state);
        sendResize(ctx.win_size, &ctx.state, &ctx.cell_width, &ctx.cell_height);
    }

    // Force re-render to recompute alpha.
    if (opacity_dirty.swap(false, .acq_rel))
        sendResize(ctx.win_size, &ctx.state, &ctx.cell_width, &ctx.cell_height);

    // Apply dark titlebar (Win32). This is a window attribute API; it's safe
    // from any thread but conceptually belongs near the paint.
    if (builtin.os.tag == .windows and dark_mode_dirty.swap(false, .acq_rel)) {
        applyDarkTitlebar(ctx.hwnd, dark_mode.load(.acquire));
    }

    // Nothing to show while the window is hidden. Bookkeeping above still
    // runs, and screen_pending stays set, so the first tick after .visible
    // paints the pending snapshot.
    if (!visible) return;

    // Only paint when there's a new screen snapshot or we have changed focus.
    if (!(screen_pending.swap(false, .acq_rel) or ctx.focused != focused)) return;
    ctx.focused = focused;

    screen_mutex.lockUncancelable(io);
    const snap_opt = screen_snap;
    screen_snap = null;
    screen_mutex.unlock(io);

    var snap = snap_opt orelse return;
    defer freeScreenSnapshot(allocator, &snap);

    ctx.state.size = .{ .x = ctx.win_size.width, .y = ctx.win_size.height };
    const font_set = wio_font_set;

    if (background_dirty.swap(false, .acq_rel)) {
        const color_u32 = background_color.load(.acquire);
        const r: u8 = @truncate(color_u32 >> 24);
        const g: u8 = @truncate(color_u32 >> 16);
        const b: u8 = @truncate(color_u32 >> 8);
        const a: u8 = @truncate(color_u32);
        gpu.setBackground(.{ .r = r, .g = g, .b = b, .a = a });
        if (builtin.os.tag == .windows and window_transparency)
            ctx.swapchain.setChromeColor(r, g, b);
    }

    ctx.frame_counter += 1;
    ctx.state.atlas.current_frame = ctx.frame_counter;

    // generate glyphs for every layer, retaining each layer's prepared
    // cell buffer for the paint phase. Generation and paint are split so all new
    // glyphs land in the atlas before any page is uploaded.
    const prepared = allocator.alloc([]gpu.Cell, snap.layers.len) catch return;
    var filled: usize = 0;
    defer {
        for (prepared[0..filled]) |lc| allocator.free(lc);
        allocator.free(prepared);
    }

    for (snap.layers, 0..) |*ls, idx| {
        const gop = ctx.layers.getOrPut(allocator, ls.id) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.last_seen_frame = ctx.frame_counter;

        const layer_cells = allocator.alloc(gpu.Cell, ls.cells.len) catch return;
        prepared[idx] = layer_cells;
        filled = idx + 1;
        @memcpy(layer_cells, ls.cells);

        var layer_prev_cp: u21 = ' ';
        var layer_prev_emoji: bool = false;
        var ci: usize = 0;
        while (ci < layer_cells.len) : (ci += 1) {
            const cell = &layer_cells[ci];
            const cp = ls.codepoints[ci];
            const w = ls.widths[ci];
            const split: gpu.GlyphSplit = switch (w) {
                2 => .left,
                0 => .right,
                else => .single,
            };
            const glyph_cp = if (w == 0) layer_prev_cp else cp;
            const emoji = if (w == 0) layer_prev_emoji else ls.emoji[ci];
            const face: gpu.Face = @fromBackingInt(@intCast(@as(u2, @truncate(cell.face))));
            const per_face = font_set.faces[@backingInt(face)];

            // Terminal-assigned double-width: generate both halves now
            if (w == 2) {
                const wide_constraint: gpu.Constraint = if (emoji) emoji_constraint else .{};
                cell.glyph_index = ctx.state.generateGlyph(per_face, face, glyph_cp, emoji, wide_constraint, 2, .left);
                const same_row = (ci % ls.width) + 1 < ls.width;
                if (same_row and ci + 1 < layer_cells.len) {
                    const placeholder = &layer_cells[ci + 1];
                    placeholder.* = cell.*;
                    placeholder.glyph_index = ctx.state.generateGlyph(per_face, face, glyph_cp, emoji, wide_constraint, 2, .right);
                    ci += 1;
                }
                layer_prev_cp = cp;
                layer_prev_emoji = emoji;
                continue;
            }

            const constraint = selectConstraint(glyph_cp, emoji);
            const cwidth: u2 = if (w == 0 or constraint.max_constraint_width < 2)
                1
            else
                symbolConstraintWidth(ls, ci);

            if (constraint.doesAnything() and cwidth == 2 and w != 0) {
                cell.glyph_index = ctx.state.generateGlyph(per_face, face, glyph_cp, emoji, constraint, 2, .left);
                if (ci + 1 < layer_cells.len) {
                    const placeholder = &layer_cells[ci + 1];
                    placeholder.foreground = cell.foreground;
                    placeholder.glyph_index = ctx.state.generateGlyph(per_face, face, glyph_cp, emoji, constraint, 2, .right);
                    ci += 1;
                }
                layer_prev_cp = cp;
                layer_prev_emoji = emoji;
                continue;
            }

            cell.glyph_index = ctx.state.generateGlyph(per_face, face, glyph_cp, emoji, constraint, cwidth, split);
            if (w != 0) {
                layer_prev_cp = cp;
                layer_prev_emoji = emoji;
            }
        }
    }

    // upload every dirty atlas page, once.
    ctx.state.flushDirty();

    // paint each layer into its offscreen pixel buffer. Re-look up the
    // LayerGpuState by id here. getOrPut calls may have resized the map,
    // so pointers taken there are not held across iterations.
    for (snap.layers, 0..) |*ls, idx| {
        const layer_state = ctx.layers.getPtr(ls.id) orelse continue;

        // layers[0] sizes the full window
        const pixel_size: @TypeOf(layer_state.pixel_size) = if (idx == 0) .{
            .x = @intCast(ctx.win_size.width),
            .y = @intCast(ctx.win_size.height),
        } else if (ls.background != null) .{
            .x = @max(ls.width * font_set.cell_size.x, ls.width_pix),
            .y = @max(ls.height * font_set.cell_size.y, ls.height_pix),
        } else .{
            .x = ls.width * font_set.cell_size.x,
            .y = ls.height * font_set.cell_size.y,
        };

        const layer_bg_alpha: u8 = if (ls.transparent_bg) 0 else if (window_transparency) blk: {
            if (idx != 0) break :blk 0;
            const op: f32 = @bitCast(background_opacity.load(.acquire));
            const ig = ignore_theme_alpha.load(.acquire);
            break :blk effectiveAlphaU8(gpu.getBackground().a, op, ig);
        } else 0xFF;

        gpu.paintLayerOffscreen(
            &ctx.state,
            layer_state,
            allocator,
            font_set,
            prepared[idx],
            ls.width,
            ls.height,
            pixel_size,
            ls.cursors,
            layer_bg_alpha,
            if (ls.background) |c| layerBackground(c) else null,
            focused,
        );
    }

    // reclaim atlas pages not referenced this frame if over budget.
    ctx.state.atlas.gc(allocator, glyph_atlas_budget_bytes);

    // GC layer state not seen for layer_gc_grace_frames
    {
        var stale: std.ArrayList(Layer.Id) = .empty;
        defer stale.deinit(allocator);
        var it = ctx.layers.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.last_seen_frame + layer_gc_grace_frames < ctx.frame_counter) {
                stale.append(allocator, entry.key_ptr.*) catch break;
            }
        }
        for (stale.items) |id| {
            if (ctx.layers.fetchRemove(id)) |kv| {
                var state = kv.value;
                state.deinit(allocator);
            }
        }
    }

    // composite every target onto its parent
    {
        const cell_w: i32 = font_set.cell_size.x;
        const cell_h: i32 = font_set.cell_size.y;
        const order = allocator.alloc(u32, snap.targets.len) catch {
            log.err("OOM building draw order", .{});
            return;
        };
        defer allocator.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, snap.targets, struct {
            fn lt(targets: []const TargetView, a: u32, b: u32) bool {
                if (targets[a].z_index != targets[b].z_index)
                    return targets[a].z_index < targets[b].z_index;
                return a > b;
            }
        }.lt);
        for (order) |idx| {
            const t = &snap.targets[idx];
            const src_id = snap.layers[t.src_index].id;
            const dst_id = snap.layers[t.parent].id;
            const src_state = ctx.layers.getPtr(src_id) orelse continue;
            const dst_state = ctx.layers.getPtr(dst_id) orelse continue;
            const dst_x: i32 = (t.dst_x_off + t.x) * cell_w + @as(i32, t.xoffset);
            const dst_y: i32 = (t.dst_y_off + t.y) * cell_h + @as(i32, t.yoffset);
            // layer shape (shared by the drop shadow and the composite clip)
            const corners: [4]f32 = .{
                @floatFromInt(@intFromBool(t.corners.top_left)),
                @floatFromInt(@intFromBool(t.corners.top_right)),
                @floatFromInt(@intFromBool(t.corners.bottom_right)),
                @floatFromInt(@intFromBool(t.corners.bottom_left)),
            };
            const radius: f32 = @floatFromInt(t.radius);
            if (t.shadow) |sh| {
                const range: i32 = sh.range;
                const ox: i32 = sh.x_offset;
                const oy: i32 = sh.y_offset;
                gpu.drawLayerShadow(dst_state, .{
                    .quad_x = dst_x + ox - range,
                    .quad_y = dst_y + oy - range,
                    .quad_w = @intCast(@as(i32, src_state.pixel_size.x) + 2 * range),
                    .quad_h = @intCast(@as(i32, src_state.pixel_size.y) + 2 * range),
                    .cut_x = @floatFromInt(range - ox),
                    .cut_y = @floatFromInt(range - oy),
                    .cut_w = @floatFromInt(src_state.pixel_size.x),
                    .cut_h = @floatFromInt(src_state.pixel_size.y),
                    .range = @floatFromInt(sh.range),
                    .power = @floatFromInt(sh.power),
                    .radius = radius,
                    .color = .{
                        @as(f32, @floatFromInt((sh.color >> 16) & 0xFF)) / 255.0,
                        @as(f32, @floatFromInt((sh.color >> 8) & 0xFF)) / 255.0,
                        @as(f32, @floatFromInt(sh.color & 0xFF)) / 255.0,
                    },
                    .alpha = @as(f32, @floatFromInt(sh.alpha)) / 255.0,
                    .edge_mask = .{
                        @floatFromInt(@intFromBool(sh.edges.top)),
                        @floatFromInt(@intFromBool(sh.edges.right)),
                        @floatFromInt(@intFromBool(sh.edges.bottom)),
                        @floatFromInt(@intFromBool(sh.edges.left)),
                    },
                    .corner_mask = corners,
                    .bleed_mask = .{
                        @floatFromInt(@intFromBool(sh.bleed.top)),
                        @floatFromInt(@intFromBool(sh.bleed.right)),
                        @floatFromInt(@intFromBool(sh.bleed.bottom)),
                        @floatFromInt(@intFromBool(sh.bleed.left)),
                    },
                });
            }
            gpu.compositeLayer(dst_state, src_state, .{
                .dst_x = if (t.fill) 0 else dst_x,
                .dst_y = if (t.fill) 0 else dst_y,
                .dst_w = if (t.fill) dst_state.pixel_size.x else if (t.dst_w != 0) t.dst_w else src_state.pixel_size.x,
                .dst_h = if (t.fill) dst_state.pixel_size.y else if (t.dst_h != 0) t.dst_h else src_state.pixel_size.y,
                .blend = switch (t.blend) {
                    .replace => .replace,
                    .src_over => .src_over,
                    .src_over_blur => .src_over_blur,
                },
                .alpha = t.alpha,
                .radius = radius,
                .corners = corners,
                .clip = if (t.clip) |c| .{ .x = c.x, .y = c.y, .w = c.w, .h = c.h } else null,
            });
        }
    }

    // present the root offscreen pixel buffer to the swapchain
    const root_state = ctx.layers.getPtr(snap.layers[0].id) orelse return;
    ctx.root_layer = snap.layers[0].id;
    const render_view: ?*const anyopaque = if (builtin.os.tag == .windows) ctx.swapchain.rtv else null;
    gpu.presentLayerToSwapchain(
        root_state,
        .{ .x = ctx.win_size.width, .y = ctx.win_size.height },
        render_view,
    );
    sg.commit();
    if (builtin.os.tag == .windows) {
        ctx.swapchain.present();
    } else if (gui_window) |w| {
        w.glSwapBuffers();
    }
}

pub fn renderActorShutdown() void {
    if (render_ctx) |*ctx| {
        const allocator = root.get_init().gpa;
        {
            var it = ctx.layers.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(allocator);
            ctx.layers.deinit(allocator);
        }
        ctx.state.deinit();
        if (builtin.os.tag == .windows) ctx.swapchain.deinit();
        gpu.deinit();
        sg.shutdown();
        if (builtin.os.tag != .windows) wio.glReleaseCurrentContext();
        render_ctx = null;
    }
    const io = root.get_io();
    screen_mutex.lockUncancelable(io);
    defer screen_mutex.unlock(io);
    if (screen_snap) |*snap| freeScreenSnapshot(root.get_init().gpa, snap);
    screen_snap = null;
    render_shutdown_done.store(true, .release);
}

fn sendResize(
    sz: wio.Size,
    state: *gpu.WindowState,
    cell_width: *u16,
    cell_height: *u16,
) void {
    cell_width.* = @intCast(@divTrunc(sz.width, wio_font_set.cell_size.x));
    cell_height.* = @intCast(@divTrunc(sz.height, wio_font_set.cell_size.y));
    state.size = .{ .x = sz.width, .y = sz.height };
    Layer.set_cell_size(wio_font_set.cell_size.x, wio_font_set.cell_size.y);
    tui_pid.send(.{
        "RDR",                        "Resize",
        cell_width.*,                 cell_height.*,
        @as(u16, @intCast(sz.width)), @as(u16, @intCast(sz.height)),
    }) catch {};
}

/// `base_layout_codepoint` is the key's PC-101 position, which the kitty
/// keyboard protocol reports as an alternate key. Pass 0 when it does not
/// apply, as for modifier and functional keys.
fn sendKey(kind: u8, codepoint: u21, shifted_codepoint: u21, base_layout_codepoint: u21, mods: input_translate.Mods) void {
    // Text is the character that would be typed: empty when ctrl/alt active,
    // shifted_codepoint when shift is held, otherwise codepoint.
    const text_cp: u21 = if (mods.ctrl or mods.alt) 0 else if (mods.shift) shifted_codepoint else codepoint;
    sendKeyText(kind, codepoint, shifted_codepoint, text_cp, base_layout_codepoint, mods);
}

// text_cp is the text the key produced, also for a chord (macOS option text)
fn sendKeyText(kind: u8, codepoint: u21, shifted_codepoint: u21, text_cp: u21, base_layout_codepoint: u21, mods: input_translate.Mods) void {
    var text_buf: [4]u8 = undefined;
    const text_len: usize = if (text_cp >= 0x20 and text_cp != 0x7f and text_cp < 0xE000)
        std.unicode.utf8Encode(text_cp, &text_buf) catch 0
    else
        0;
    tui_pid.send(.{
        "RDR",                       "I",
        kind,                        @as(u21, codepoint),
        @as(u21, shifted_codepoint), text_buf[0..text_len],
        @as(u8, @bitCast(mods)),     @as(u21, base_layout_codepoint),
    }) catch {};
}

// On macOS only the option key from macos_option_as_alt is alt, the other one types text.
fn optionIsAlt() bool {
    if (builtin.os.tag != .macos) return true;
    const left = held_buttons.has(.left_alt);
    const right = held_buttons.has(.right_alt);
    return switch (@as(gui_config.MacosOptionAsAlt, @fromBackingInt(@intCast(option_as_alt.load(.acquire))))) {
        .left => left or !right,
        .right => right or !left,
        .none => false,
    };
}

fn syncModifiers(modifiers: wio.Modifiers, current_button: ?wio.Button) input_translate.Mods {
    wio_modifiers = modifiers;
    var mods = input_translate.fromWioModifiers(modifiers);
    if (mods.alt and !optionIsAlt()) mods.alt = false;
    // A modifier state change caused by pressing/releasing a modifier key is
    // already reported by the button handler.
    var skip_shift = false;
    var skip_alt = false;
    var skip_ctrl = false;
    var skip_super = false;
    if (current_button) |b| switch (b) {
        .left_shift, .right_shift => skip_shift = true,
        .left_alt, .right_alt => skip_alt = true,
        .left_control, .right_control => skip_ctrl = true,
        .left_gui, .right_gui => skip_super = true,
        else => {},
    };
    if (mods.shift != last_mods.shift) {
        last_mods.shift = mods.shift;
        if (!skip_shift)
            sendKey(if (last_mods.shift) press else release, vaxis.Key.left_shift, vaxis.Key.left_shift, 0, last_mods);
    }
    if (mods.alt != last_mods.alt) {
        last_mods.alt = mods.alt;
        if (!skip_alt)
            sendKey(if (last_mods.alt) press else release, vaxis.Key.left_alt, vaxis.Key.left_alt, 0, last_mods);
    }
    if (mods.ctrl != last_mods.ctrl) {
        last_mods.ctrl = mods.ctrl;
        if (!skip_ctrl)
            sendKey(if (last_mods.ctrl) press else release, vaxis.Key.left_control, vaxis.Key.left_control, 0, last_mods);
    }
    if (mods.super != last_mods.super) {
        last_mods.super = mods.super;
        if (!skip_super)
            sendKey(if (last_mods.super) press else release, vaxis.Key.left_super, vaxis.Key.left_super, 0, last_mods);
    }
    last_mods = mods;
    return mods;
}

const ID_ICON_FLOW = 1; // must match src/win32/flow.rc

fn applyDarkTitlebar(hwnd: win32.HWND, dark: bool) void {
    if (builtin.os.tag != .windows) return;
    const value: c_int = if (dark) 1 else 0;
    const hr = win32.DwmSetWindowAttribute(
        hwnd,
        win32.DWMWA_USE_IMMERSIVE_DARK_MODE,
        &value,
        @sizeOf(@TypeOf(value)),
    );
    if (hr < 0) log.warn("DwmSetWindowAttribute(dark={}) failed", .{dark});
}

fn applyWindowIcons(hwnd: win32.HWND) void {
    if (builtin.os.tag != .windows) return;
    const hinst = win32.GetModuleHandleW(null);
    const dpi = win32.GetDpiForWindow(hwnd);
    const small_x = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CXSMICON), dpi);
    const small_y = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CYSMICON), dpi);
    const large_x = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CXICON), dpi);
    const large_y = win32.GetSystemMetricsForDpi(@backingInt(win32.SM_CYICON), dpi);
    const small = win32.LoadImageW(hinst, @ptrFromInt(ID_ICON_FLOW), .ICON, small_x, small_y, win32.LR_SHARED) orelse {
        log.warn("LoadImage small icon failed", .{});
        return;
    };
    const large = win32.LoadImageW(hinst, @ptrFromInt(ID_ICON_FLOW), .ICON, large_x, large_y, win32.LR_SHARED) orelse {
        log.warn("LoadImage large icon failed", .{});
        return;
    };
    _ = win32.SendMessageW(hwnd, win32.WM_SETICON, win32.ICON_SMALL, @bitCast(@intFromPtr(small)));
    _ = win32.SendMessageW(hwnd, win32.WM_SETICON, win32.ICON_BIG, @bitCast(@intFromPtr(large)));
}
