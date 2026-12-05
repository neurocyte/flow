//! A virtual terminal widget
const Terminal = @This();

const std = @import("std");
const builtin = @import("builtin");
const ansi = @import("ansi.zig");
pub const Parser = @import("Parser.zig");
const vaxis = @import("vaxis");
const cbor = @import("cbor");
const xterm = @import("xterm");
const root = @import("soft_root").root;

// Platform-specific pty/command implementations
const is_windows = builtin.os.tag == .windows;
pub const Command = if (is_windows) @import("CommandWindows.zig") else @import("Command.zig");
const Pty = if (is_windows) @import("ConPTY.zig") else @import("Pty.zig");
pub const ConPTY = if (is_windows) Pty else void;
const Winsize = vaxis.Winsize;
pub const Screen = @import("Screen.zig");
pub const ProgramStatus = @import("ProgramStatus.zig");
pub const WtProfiles = @import("WtProfiles.zig");
pub const Profile = @import("Profile.zig");
pub const command_line = @import("command_line");
const Key = vaxis.Key;
const key = @import("key.zig");
const win32_key = @import("win32_key.zig");
const mouse = @import("mouse.zig");

pub const Event = union(enum) {
    exited: u8,
    redraw,
    bell,
    title_change: []const u8,
    pwd_change: []const u8,
    /// OSC 52 copy: terminal app wrote to a selection. Text is owned by the Terminal
    /// allocator; the event handler must NOT free it (Terminal manages the buffer).
    osc_copy: struct { selection: Selection, text: []const u8 },
    /// OSC 52 paste request: terminal app wants the contents of a selection.
    /// The handler should call Terminal.respondOsc52Paste() with the text.
    osc_paste_request: Selection,
    /// OSC 10/11/12 set: app overrode fg, bg, or cursor colour.
    /// null means "reset to default" for that slot.
    color_change: struct {
        fg: ?[3]u8,
        bg: ?[3]u8,
        cursor: ?[3]u8,
    },
    /// OSC 133 prompt mark received. Carries the current shell state
    shell_state_change: Screen.ShellState,
    /// OSC 22 set: app requested a mouse pointer (cursor) shape.
    pointer_shape_change: vaxis.Mouse.Shape,
    /// OSC 7501 program status report, and the OSC 133 A and RIS lifecycle points
    program_status: ProgramStatus.Event,

    pub const Handler = *const fn (ctx: *HandlerContext, event: @This()) error{TerminalHandlerFailed}!void;
    pub const HandlerContext = anyopaque;
};

const log = std.log.scoped(.terminal);

pub const Options = struct {
    scrollback_bytes: usize = 8 << 20,
    clear_scrollback: bool = true,
    frame_time_us: u64 = std.time.us_per_s / 60,
    /// delay publishing new output so bursts coalesce into frames
    /// this gives an automatic synchronized update effect and reduces flicker
    input_delay_us: u64 = 3 * std.time.us_per_ms,
    winsize: Winsize = .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 },
    initial_working_directory: ?[]const u8 = null,
    macos_login_shell: @import("config").MacosLoginShell = .login,
};

/// history rows that are kept as cells, older rows are in the cold store
const hot_scrollback_rows = 256;

fn initPrimary(allocator: std.mem.Allocator, cols: u16, rows: u16, scrollback_bytes: usize) !Screen {
    var screen = try Screen.initScrollback(allocator, cols, rows, if (scrollback_bytes == 0) 0 else hot_scrollback_rows);
    errdefer screen.deinit(allocator);
    if (scrollback_bytes > 0) try screen.createCold(allocator, scrollback_bytes);
    return screen;
}

pub const Mode = struct {
    origin: bool = false,
    autowrap: bool = true,
    cursor: bool = true,
    sync: bool = false,
    keypad_application: bool = false,
    /// DECCKM: when true, arrow keys send ESC O A/B/C/D instead of ESC [ A/B/C/D
    cursor_keys_app: bool = false,
    /// Mouse reporting mode
    mouse: MouseMode = .none,
    /// SGR extended mouse coordinates (mode 1006); always enabled alongside any mouse mode
    mouse_sgr: bool = false,
    /// SGR-Pixels mouse coordinates (mode 1016): report position in pixels, not cells
    mouse_pixel: bool = false,
    /// DECSET 2004: wrap pasted text in ESC[200~ / ESC[201~ markers
    bracketed_paste: bool = false,
    /// DECSET 2031: send unsolicited color scheme reports (CSI ? 997 ; Ps n)
    color_scheme_updates: bool = false,
    /// DECSET 2048: send unsolicited size reports (CSI 48 ; rows ; cols ; height_px ; width_px t)
    in_band_resize: bool = false,
    /// IRM (SM/RM 4): printed characters shift existing cells right instead of overwriting
    insert: bool = false,
    /// DECSET 9001: win32-input-mode, keys are sent as INPUT_RECORDs (requested by ConPTY)
    win32_input: bool = false,
};

pub const MouseMode = enum {
    /// No mouse reporting
    none,
    /// X10 compatibility: only button-press events, no release, no motion
    x10,
    /// Normal: press and release events
    normal,
    /// Button-event: press, release, and drag (motion while button held)
    button_event,
    /// Any-event: press, release, and all motion
    any_event,
};

pub const Charset = enum {
    /// US ASCII - pass characters through unchanged
    ascii,
    /// DEC Special Character and Line Drawing Set (ESC ( 0)
    dec_special,
};

pub const ColorScheme = enum(u8) { dark = 1, light = 2 };

/// Snapshot taken by DECSC (ESC 7) / SCOSC (CSI s) and reapplied by
/// DECRC (ESC 8) / SCORC (CSI u). Covers the cursor position plus the
/// attributes the VT spec says travel with it.
pub const SavedCursor = struct {
    row: u16 = 0,
    col: u16 = 0,
    pending_wrap: bool = false,
    style: vaxis.Style = .{},
    charset_g0: Charset = .ascii,
    charset_g1: Charset = .ascii,
    charset_shifted: bool = false,
    origin: bool = false,
};

pub const InputEvent = union(enum) {
    key_press: vaxis.Key,
    key_repeat: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
};

io: std.Io,
allocator: std.mem.Allocator,
scrollback_bytes: usize,
clear_scrollback: bool,

pty: Pty,
pty_writer: std.Io.File.Writer,
cmd: Command,

/// the screens we draw from
frames: Frames,
frame_time_us: u64,
input_delay_us: u64,
last_publish_us: i64 = 0,
front_mutex: std.Io.Mutex = .init,

/// the back screens
back_screen: *Screen = undefined,
back_screen_pri: Screen,
back_screen_alt: Screen,
// only applies to primary screen
/// written by the tui, read at each publish
scroll_offset: std.atomic.Value(usize) = .init(0),
/// history rows of the last published frame
history_rows: std.atomic.Value(usize) = .init(0),
want_top_rows: std.atomic.Value(u8) = .init(0),
/// the range is protected by back_mutex
selection: Screen.SelectionWatch = .{},
cold_view: ?ColdView = null,
back_mutex: std.Io.Mutex = .init,
// dirty is protected by back_mutex. Only access this field when you hold that mutex
dirty: bool = false,
dirty_since_us: i64 = 0,

mode: Mode = .{},

/// Default colours reported in response to OSC 10/11 queries.
/// Set by the embedding widget after each render so apps get accurate colours.
/// Stored as 8-bit RGB; the OSC response scales to 16-bit (xx/xx pattern).
/// Colours set by the embedding widget. Used for OSC queries.
fg_color: [3]u8 = .{ 0xff, 0xff, 0xff },
bg_color: [3]u8 = .{ 0x00, 0x00, 0x00 },
/// 256-colour palette stored and fetched by OSC 4 queries.
palette: [256][3]u8 = xterm_palette_default,
/// The palette an OSC 104 / RIS reset restores.
palette_default: [256][3]u8 = xterm_palette_default,
/// Set once a client overrides any entry.
palette_modified: bool = false,
/// Colours overridden by the terminal application via OSC 10/11/12.
/// null = not overridden (fall back to fg_color/bg_color/default cursor).
app_fg_color: ?[3]u8 = null,
app_bg_color: ?[3]u8 = null,
app_cursor_color: ?[3]u8 = null,
/// The host color scheme reported in response to color scheme queries (CSI ? 996 n).
color_scheme: ColorScheme = .dark,

/// G0 and G1 character set designations
/// ESC ( X designates G0, ESC ) X designates G1
charset_g0: Charset = .ascii,
charset_g1: Charset = .ascii,
/// When true, G1 is active (SO); when false, G0 is active (SI / default).
charset_shifted: bool = false,

/// Cursor state saved by DECSC/SCOSC, restored by DECRC/SCORC.
saved_cursor_pri: ?SavedCursor = null,
saved_cursor_alt: ?SavedCursor = null,

/// XTMODKEYS modifyOtherKeys level (CSI > 4 ; Pv m): 0 off, 1, or 2.
modify_other_keys: u8 = 0,

tab_stops: std.ArrayList(u16),
title: std.ArrayList(u8) = .empty,
/// XTWINOPS 22/23 title save/restore stack (owns each entry)
title_stack: std.ArrayList([]u8) = .empty,
working_directory: std.ArrayList(u8) = .empty,
program_status_text: ProgramStatus.DecodeBuffer = .{},
osc_9_4_progress: enum { mapped, ignored } = .mapped,

/// When the in-progress synchronized update (DECSET 2026) stops being honoured.
sync_deadline_ms: i64 = 0,

/// Size of a single cell in pixels, derived from every winsize we are given.
/// Zero means the embedding widget could not determine the display geometry.
cell_pixel_w: u16 = 0,
cell_pixel_h: u16 = 0,

last_printed_buf: [Screen.Grapheme.inline_capacity]u8 = undefined, // for REP (CSI b)
last_printed_len: u8 = 0,
/// Scratch buffer for decoding OSC 52 base64 clipboard data.
osc52_buf: std.ArrayList(u8) = .empty,
/// Pending OSC 52 reads. Query eplies are held until a reads end so that
/// the terminal gets replies in query order.
osc52_reads: usize = 0,
held_replies: std.Io.Writer.Allocating,

/// Mouse pointer shape last requested by the app via OSC 22.
pointer_shape: vaxis.Mouse.Shape = .default,

/// initialize a Terminal. This sets the size of the underlying pty and allocates the sizes of the
/// screen
pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    opts: Options,
    write_buf: []u8,
) !Terminal {
    // Verify we have an absolute path
    if (opts.initial_working_directory) |pwd| {
        if (!std.fs.path.isAbsolute(pwd)) return error.InvalidWorkingDirectory;
    }
    // Dupe argv so Terminal owns the strings for its full lifetime.
    const argv_owned = try allocator.alloc([]const u8, argv.len);
    errdefer {
        for (argv_owned) |a| allocator.free(a);
        allocator.free(argv_owned);
    }
    for (argv, argv_owned) |src_arg, *dst| dst.* = try allocator.dupe(u8, src_arg);

    var pty = if (is_windows)
        try Pty.init(allocator, io, opts.winsize)
    else blk: {
        const p = try Pty.init();
        try p.setSize(opts.winsize);
        break :blk p;
    };
    errdefer pty.deinit(io);

    const cmd: Command = if (is_windows) .{
        .argv = argv_owned,
        .env_map = env,
        .working_directory = opts.initial_working_directory,
    } else .{
        .argv = argv_owned,
        .env_map = env,
        .pty = pty,
        .working_directory = opts.initial_working_directory,
        .macos_login_shell = opts.macos_login_shell,
    };
    var tabs: std.ArrayList(u16) = try .initCapacity(allocator, opts.winsize.cols / 8);
    var col: u16 = 0;
    while (col < opts.winsize.cols) : (col += 8) {
        try tabs.append(allocator, col);
    }
    return .{
        .io = io,
        .allocator = allocator,
        .pty = pty,
        .pty_writer = if (is_windows)
            pty.inputFile().writerStreaming(io, write_buf)
        else
            pty.pty.writerStreaming(io, write_buf),
        .cmd = cmd,
        .scrollback_bytes = opts.scrollback_bytes,
        .clear_scrollback = opts.clear_scrollback,
        .frames = try .init(allocator, opts.winsize.cols, opts.winsize.rows),
        .frame_time_us = opts.frame_time_us,
        .input_delay_us = opts.input_delay_us,
        .back_screen_pri = try initPrimary(allocator, opts.winsize.cols, opts.winsize.rows, opts.scrollback_bytes),
        .back_screen_alt = try Screen.init(allocator, opts.winsize.cols, opts.winsize.rows),
        .tab_stops = tabs,
        .cell_pixel_w = cellPixelsOf(opts.winsize).w,
        .cell_pixel_h = cellPixelsOf(opts.winsize).h,
        .held_replies = .init(allocator),
    };
}

/// release all resources of the Terminal
pub fn deinit(self: *Terminal) void {
    self.cmd.kill();
    // cmd.wait() is called by the pty read loop after it sees EIO/EOF
    for (self.cmd.argv) |a| self.allocator.free(a);
    self.allocator.free(self.cmd.argv);
    self.pty.deinit(self.io);
    self.dropColdView();
    self.frames.deinit(self.allocator);
    self.back_screen_pri.deinit(self.allocator);
    self.back_screen_alt.deinit(self.allocator);
    self.osc52_buf.deinit(self.allocator);
    self.held_replies.deinit();
    self.tab_stops.deinit(self.allocator);
    self.title.deinit(self.allocator);
    for (self.title_stack.items) |t| self.allocator.free(t);
    self.title_stack.deinit(self.allocator);
    self.working_directory.deinit(self.allocator);
}

pub fn spawn(self: *Terminal) !void {
    self.back_screen = &self.back_screen_pri;
    self.attachSelection();

    if (is_windows)
        try self.cmd.spawn(self.allocator, &self.pty)
    else
        try self.cmd.spawn(self.allocator);

    self.working_directory.clearRetainingCapacity();
    if (self.cmd.working_directory) |pwd| {
        try self.working_directory.appendSlice(self.allocator, pwd);
    } else {
        const pwd = std.Io.Dir.cwd();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try pwd.realPath(self.io, &buffer);
        try self.working_directory.appendSlice(self.allocator, buffer[0..len]);
    }

    if (!is_windows) {
        // Set the pty master fd to non-blocking so reads return EAGAIN
        // when no data is available rather than blocking.
        const posix = std.posix;
        const cur_flags = std.c.fcntl(self.pty.pty.handle, @as(c_int, posix.F.GETFL));
        if (cur_flags >= 0) {
            var flags: std.c.O = @bitCast(@as(u32, @intCast(cur_flags)));
            flags.NONBLOCK = true;
            _ = std.c.fcntl(self.pty.pty.handle, @as(c_int, posix.F.SETFL), @as(u32, @bitCast(flags)));
        }
    }
}

/// Replace the running command with a new one, keeping the existing screens.
pub fn respawn(
    self: *Terminal,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    working_directory: ?[]const u8,
    write_buf: []u8,
) !void {
    // tear down the old command and pty, leaving the screens untouched
    self.cmd.kill();
    for (self.cmd.argv) |a| self.allocator.free(a);
    self.allocator.free(self.cmd.argv);
    self.pty.deinit(self.io);

    const argv_owned = try self.allocator.alloc([]const u8, argv.len);
    errdefer {
        for (argv_owned) |a| self.allocator.free(a);
        self.allocator.free(argv_owned);
    }
    for (argv, argv_owned) |src_arg, *dst| dst.* = try self.allocator.dupe(u8, src_arg);

    const ws: Winsize = self.winsizeForScreen();
    var new_pty = if (is_windows)
        try Pty.init(self.allocator, self.io, ws)
    else blk: {
        const p = try Pty.init();
        try p.setSize(ws);
        break :blk p;
    };
    errdefer new_pty.deinit(self.io);

    self.pty = new_pty;
    self.pty_writer = if (is_windows)
        new_pty.inputFile().writerStreaming(self.io, write_buf)
    else
        new_pty.pty.writerStreaming(self.io, write_buf);
    self.cmd = if (is_windows) .{
        .argv = argv_owned,
        .env_map = env,
        .working_directory = working_directory,
    } else .{
        .argv = argv_owned,
        .env_map = env,
        .pty = new_pty,
        .working_directory = working_directory,
        .macos_login_shell = self.cmd.macos_login_shell,
    };
    // A new command starts with default terminal modes, like a fresh shell.
    self.mode = .{};
    try self.spawn();
}

/// resize the screen. Locks access to the back screen. Should only be called from the main thread.
/// This is safe to call every render cycle: there is a guard to only perform a resize if the size
/// of the window has changed.
pub fn resize(self: *Terminal, ws: Winsize, reflow: bool) !void {
    const cell = cellPixelsOf(ws);
    const pixels_changed = cell.w != self.cell_pixel_w or cell.h != self.cell_pixel_h;
    self.cell_pixel_w = cell.w;
    self.cell_pixel_h = cell.h;

    // don't deinit with no size change
    if (ws.cols == self.frames.front().width and
        ws.rows == self.frames.rows)
    {
        if (pixels_changed) {
            try self.pty.setSize(ws);
            if (self.mode.in_band_resize) self.reportSize() catch |e| log.warn("in band size report failed: {t}", .{e});
        }
        return;
    }

    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);

    self.dropColdView();
    const pri_state = self.back_screen_pri.appState();
    const alt_state = self.back_screen_alt.appState();
    const width_unchanged = ws.cols == self.back_screen_pri.width;
    const fits = ws.rows <= self.back_screen_pri.buf.len / self.back_screen_pri.width;
    if (!(width_unchanged and fits and self.back_screen == &self.back_screen_pri))
        self.invalidateSelection();
    if (width_unchanged and fits) {
        const scroll_offset = self.scrollOffset();
        const top = self.back_screen_pri.historySize() -| scroll_offset;
        self.back_screen_pri.resizeVertical(self.allocator, ws.rows);
        try self.frames.resize(self.allocator, ws.cols, ws.rows);
        self.back_screen_alt.deinit(self.allocator);
        self.back_screen_alt = try Screen.init(self.allocator, ws.cols, ws.rows);
        // keep the top row of a scrolled view
        self.setScrollOffset(if (scroll_offset == 0) 0 else self.back_screen_pri.historySize() -| top);
    } else if (reflow) {
        try self.resizeReflow(ws);
    } else {
        try self.frames.resize(self.allocator, ws.cols, ws.rows);

        var new_pri = try Screen.initScrollback(self.allocator, ws.cols, ws.rows, self.back_screen_pri.buf.len / self.back_screen_pri.width - self.back_screen_pri.height);
        try self.back_screen_pri.copyHistoryTo(self.allocator, &new_pri);
        try self.back_screen_pri.copyViewportTo(self.allocator, &new_pri);
        new_pri.takeCold(&self.back_screen_pri);
        self.back_screen_pri.deinit(self.allocator);
        self.back_screen_pri = new_pri;
        self.back_screen_alt.deinit(self.allocator);
        self.back_screen_alt = try Screen.init(self.allocator, ws.cols, ws.rows);
        self.setScrollOffset(@min(self.scrollOffset(), self.back_screen_pri.historySize()));
    }
    self.back_screen_pri.setAppState(pri_state);
    self.back_screen_alt.setAppState(alt_state);
    self.attachSelection();

    _ = try self.publishLocked(.now, @ptrCast(self), ignoreTerminalEvent);

    try self.pty.setSize(ws);
    if (self.mode.in_band_resize) self.reportSize() catch |e| log.warn("in band size report failed: {t}", .{e});
}

fn ignoreTerminalEvent(_: *Event.HandlerContext, _: Event) error{TerminalHandlerFailed}!void {}

fn resizeReflow(self: *Terminal, ws: Winsize) !void {
    const old = &self.back_screen_pri;
    const content_rows = old.contentRows();
    const first = @min(old.cold_overlap, content_rows);
    const cursor: Screen.CellPosition = .{
        .row = content_rows -| 1,
        .col = if (old.cursor.pending_wrap) old.width else old.cursor.col,
    };

    // the top of a scrolled view, it stays the top after the reflow
    const scroll_offset = self.scrollOffset();
    const Top = union(enum) {
        bottom,
        hot: usize,
        cold: struct { line: u64, cells: usize },
    };
    const top: Top = if (scroll_offset == 0)
        .bottom
    else if (scroll_offset <= old.hotHistorySize())
        .{ .hot = @max(first, old.visible_top - scroll_offset) }
    else blk: {
        const cold = old.cold orelse break :blk .bottom;
        const row = old.coldRows() -| (scroll_offset - old.hotHistorySize());
        const pos = (cold.locate_row(row) catch null) orelse break :blk .bottom;
        break :blk .{ .cold = .{ .line = pos.line, .cells = @as(usize, pos.row) * old.width } };
    };
    const split = switch (top) {
        .hot => |row| @min(row, cursor.row),
        else => first,
    };
    const hard_break = split > first and !old.rowWrapped(split - 1);

    var above: std.Io.Writer.Allocating = .init(self.allocator);
    defer above.deinit();
    try old.encodeRows(&above.writer, first, split);
    var below: std.Io.Writer.Allocating = .init(self.allocator);
    defer below.deinit();
    try old.encodeRowsUntil(&below.writer, split, cursor);
    var after_cursor: std.Io.Writer.Allocating = .init(self.allocator);
    defer after_cursor.deinit();
    try old.encodeRowFrom(&after_cursor.writer, cursor);

    try self.frames.resize(self.allocator, ws.cols, ws.rows);
    {
        var new_pri = try Screen.initScrollback(self.allocator, ws.cols, ws.rows, old.buf.len / old.width - old.height);
        new_pri.takeCold(old);
        old.deinit(self.allocator);
        self.back_screen_pri = new_pri;
    }
    self.back_screen_alt.deinit(self.allocator);
    self.back_screen_alt = try Screen.init(self.allocator, ws.cols, ws.rows);

    const on_primary = self.back_screen == &self.back_screen_pri;
    const saved_mode = self.mode;
    self.back_screen = &self.back_screen_pri;
    self.mode = .{};
    defer {
        self.mode = saved_mode;
        self.back_screen = if (on_primary) &self.back_screen_pri else &self.back_screen_alt;
    }

    var parser: Parser = .{ .buf = .init(self.allocator) };
    defer parser.buf.deinit();
    const pri = &self.back_screen_pri;
    _ = self.processOutput(&parser, above.written(), @ptrCast(self), ignoreTerminalEvent, true) catch {};
    if (hard_break)
        _ = self.processOutput(&parser, "\r\n", @ptrCast(self), ignoreTerminalEvent, true) catch {};
    const hot_top = self.rowNumber(pri.visible_top + pri.cursor.row + @intFromBool(pri.cursor.pending_wrap and !hard_break));

    _ = self.processOutput(&parser, below.written(), @ptrCast(self), ignoreTerminalEvent, true) catch {};
    const cursor_row = self.rowNumber(pri.visible_top + pri.cursor.row);
    const cursor_col = pri.cursor.col;
    const cursor_pending_wrap = pri.cursor.pending_wrap;

    _ = self.processOutput(&parser, after_cursor.written(), @ptrCast(self), ignoreTerminalEvent, true) catch {};
    const cursor_buf_row = cursor_row -| pri.coldRows() + pri.cold_overlap;
    pri.cursor.row = @intCast(@min(pri.height - 1, cursor_buf_row -| pri.visible_top));
    pri.cursor.col = cursor_col;
    pri.cursor.pending_wrap = cursor_pending_wrap;

    const new_top: ?usize = switch (top) {
        .bottom => null,
        .hot => hot_top,
        .cold => |pos| blk: {
            const cold = pri.cold orelse break :blk null;
            const line_row = (cold.row_of(pos.line) catch null) orelse break :blk 0;
            const line = (cold.get(pos.line) catch null) orelse break :blk line_row;
            break :blk line_row + @min(pos.cells / @max(1, cold.cols), line.rows(cold.cols) - 1);
        },
    };
    self.setScrollOffset(if (new_top) |row| pri.historySize() -| row else 0);
}

/// rows of the cold store, as cells at the current width
const ColdView = struct {
    screen: Screen,
    first_row: usize,
    requested: usize,
    rows: usize,
    /// row of `screen` that holds `first_row`
    screen_row: usize,
    hot_rows: usize,
    head: u64,
    tail: u64,
};

fn dropColdView(self: *Terminal) void {
    if (self.cold_view) |*view| view.screen.deinit(self.allocator);
    self.cold_view = null;
}

fn coldView(self: *Terminal, first_row: usize, rows: usize) !?*ColdView {
    const cold = self.back_screen_pri.cold orelse return null;
    if (self.cold_view) |*view| {
        if (view.first_row == first_row and view.requested == rows and view.head == cold.head and view.tail == cold.tail and
            view.hot_rows == 0 and view.screen.width == self.back_screen_pri.width) return view;
    }
    self.dropColdView();
    self.cold_view = try self.buildColdView(first_row, rows) orelse return null;
    return &self.cold_view.?;
}

fn buildColdView(self: *Terminal, first_row: usize, rows: usize) !?ColdView {
    const cold = self.back_screen_pri.cold orelse return null;
    const pos = try cold.locate_row(first_row) orelse return null;
    const back = &self.back_screen_pri;
    const cold_rows = @min(rows, back.coldRows() - first_row);
    const hot_rows = @min(rows - cold_rows, back.buf.len / back.width - back.cold_overlap);

    var text: std.Io.Writer.Allocating = .init(self.allocator);
    defer text.deinit();
    const wanted = pos.row + cold_rows;
    var fed: usize = 0;
    var height: usize = 0;
    var iter = try cold.iterate(pos.line);
    while (fed < wanted) {
        const line = try iter.next() orelse break;
        if (fed > 0) try text.writer.writeAll("\r\n");
        try text.writer.writeAll(line.text);
        fed += line.rows(cold.cols);
        // one more row for each line, a wide character at the end of a row can add a row
        height += line.rows(cold.cols) + 1;
    }

    height = @min(std.math.maxInt(u16), @max(height, wanted + hot_rows));
    var screen = try Screen.init(self.allocator, back.width, @intCast(height));
    errdefer screen.deinit(self.allocator);
    try self.replay(&screen, text.written());
    const copied = @min(hot_rows, height - @min(height, wanted));
    for (0..copied * back.width) |i|
        try screen.buf[wanted * back.width + i].copyFrom(self.allocator, back.buf[back.cold_overlap * back.width + i]);
    return .{
        .screen = screen,
        .first_row = first_row,
        .requested = rows,
        .rows = @min(cold_rows, height - @min(height, pos.row)) + copied,
        .screen_row = pos.row,
        .hot_rows = copied,
        .head = cold.head,
        .tail = cold.tail,
    };
}

pub fn scrollOffset(self: *const Terminal) usize {
    return self.scroll_offset.load(.acquire);
}

fn setScrollOffset(self: *Terminal, offset: usize) void {
    self.scroll_offset.store(offset, .release);
}

/// history rows of the last published frame
pub fn historyRows(self: *const Terminal) usize {
    return if (self.back_screen == &self.back_screen_pri) self.history_rows.load(.acquire) else 0;
}

/// history rows of the back screen at this moment
pub fn liveHistoryRows(self: *Terminal) usize {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    return self.back_screen.historySize();
}

pub fn viewTop(self: *const Terminal) usize {
    const history = self.historyRows();
    return history - @min(history, self.scrollOffset());
}

pub fn selectionGen(self: *const Terminal) usize {
    return self.selection.gen.load(.acquire);
}

pub fn selectionShift(self: *const Terminal) isize {
    return self.selection.shift.load(.acquire);
}

fn invalidateSelection(self: *Terminal) void {
    self.selection.invalidate();
}

fn attachSelection(self: *Terminal) void {
    self.back_screen_pri.selection = &self.selection;
    self.back_screen_alt.selection = &self.selection;
}

pub const RowRange = Screen.RowRange;
pub const SelectionState = struct { gen: usize, shift: isize };

pub fn watchSelection(self: *Terminal, range: ?RowRange) SelectionState {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    self.selection.range = range;
    return .{ .gen = self.selectionGen(), .shift = self.selectionShift() };
}

fn invalidateSelectionCursorRow(self: *Terminal) void {
    const row = self.back_screen.cursor.row;
    self.back_screen.invalidateSelectionRows(row, row);
}

pub fn droppedRows(self: *const Terminal) usize {
    const back = self.back_screen;
    return if (back.cold) |cold| cold.dropped_rows else back.dropped;
}

pub fn rowNumber(self: *const Terminal, buf_row: usize) usize {
    const back = self.back_screen;
    return back.coldRows() + buf_row -| back.cold_overlap;
}

pub const Window = struct {
    allocator: std.mem.Allocator,
    screen: Screen,
    row: usize,
    rows: usize,

    pub fn deinit(self: *Window) void {
        self.screen.deinit(self.allocator);
    }
};

pub fn window(self: *Terminal, first: usize, rows: usize) !?Window {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    const back = self.back_screen;
    if (back.width == 0) return null;
    const cold_rows = back.coldRows();
    if (first < cold_rows) {
        const view = try self.buildColdView(first, rows) orelse return null;
        return .{ .allocator = self.allocator, .screen = view.screen, .row = view.screen_row, .rows = view.rows };
    }
    const row = first - cold_rows + back.cold_overlap;
    const total = back.buf.len / back.width;
    if (row >= total) return null;
    const count = @min(rows, total - row, std.math.maxInt(u16));
    if (count == 0) return null;
    var screen = try Screen.init(self.allocator, back.width, @intCast(count));
    errdefer screen.deinit(self.allocator);
    for (0..count * back.width) |i|
        try screen.buf[i].copyFrom(self.allocator, back.buf[row * back.width + i]);
    return .{ .allocator = self.allocator, .screen = screen, .row = 0, .rows = count };
}

pub fn extractRangeText(self: *Terminal, allocator: std.mem.Allocator, first: usize, last: usize, out: *std.ArrayList(u8)) !void {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    const back = self.back_screen;
    const cold_rows = back.coldRows();
    const hot_first = @max(first, cold_rows) - cold_rows + back.cold_overlap;
    const hot_last = @max(last, cold_rows) - cold_rows + back.cold_overlap;
    if (back.cold) |cold| if (first < cold_rows) if (try cold.locate_row(first)) |pos| {
        var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, out);
        defer out.* = writer.toArrayList();
        var row = first - pos.row;
        var iter = try cold.iterate(pos.line);
        while (row < @min(last, cold_rows)) {
            const line = try iter.next() orelse break;
            try Screen.LineStore.write_plain(&writer.writer, line.text);
            row += line.rows(cold.cols);
            if (row < last) try writer.writer.writeByte('\n');
        }
    };
    try back.extractRangeText(allocator, hot_first, hot_last, out);
}

pub const CommandMark = struct {
    kind: Screen.PromptMarkKind,
    row: usize,
    /// first row with content
    top: usize,
    exit_code: ?i32,
};

pub const CommandOutputRange = struct {
    start: usize,
    end: usize,
    exit_code: ?i32,
    state: State = .done,

    pub const State = enum { done, running };
};

/// all prompt marks of the primary screen, oldest first, with row numbers
pub fn commandMarks(self: *Terminal, allocator: std.mem.Allocator) ![]CommandMark {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    const back = &self.back_screen_pri;
    var marks: std.ArrayList(CommandMark) = .empty;
    errdefer marks.deinit(allocator);
    const cold_rows = back.coldRows();
    if (back.cold) |cold| {
        var next = try cold.find_marked(cold.first_line, .newer);
        while (next) |line_no| : (next = try cold.find_marked(line_no + 1, .newer)) {
            const line = try cold.get(line_no) orelse break;
            const first_row = try cold.row_of(line_no) orelse break;
            var iter = line.marks.bytes;
            var count = cbor.decodeArrayHeader(&iter) catch break;
            while (count > 0) : (count -= 1) {
                var col: usize = 0;
                var mark: CommandMark = undefined;
                var click_events: bool = false;
                if (!(cbor.matchValue(&iter, .{
                    cbor.extract(&col),
                    cbor.extract(&mark.kind),
                    cbor.extract(&mark.exit_code),
                    cbor.extract(&click_events),
                }) catch break)) break;
                mark.row = first_row + col / @max(1, cold.cols);
                mark.top = if (line.display_width == 0) mark.row + 1 else mark.row;
                try marks.append(allocator, mark);
            }
            if (line_no + 1 >= cold.end_line()) break;
        }
    }
    for (back.prompt_marks.items) |mark| {
        if (mark.row < back.cold_overlap) continue;
        const offset = cold_rows - back.cold_overlap;
        try marks.append(allocator, .{
            .kind = mark.kind,
            .row = offset + mark.row,
            .top = offset + back.commandTopRow(mark.row),
            .exit_code = mark.exit_code,
        });
    }
    return marks.toOwnedSlice(allocator);
}

pub fn prevCommandRow(marks: []const CommandMark, row: usize) ?usize {
    var best: ?usize = null;
    for (marks) |mark| {
        if (mark.kind != .prompt_start or mark.top >= row) continue;
        if (best == null or mark.top > best.?) best = mark.top;
    }
    return best;
}

pub fn nextCommandRow(marks: []const CommandMark, row: usize) ?usize {
    var best: ?usize = null;
    for (marks) |mark| {
        if (mark.kind != .prompt_start or mark.top <= row) continue;
        if (best == null or mark.top < best.?) best = mark.top;
    }
    return best;
}

pub fn lastCommandRow(marks: []const CommandMark) ?usize {
    return prevCommandRow(marks, std.math.maxInt(usize));
}

pub fn lastCommandOutputRange(marks: []const CommandMark, end_row: usize) ?CommandOutputRange {
    var i: usize = marks.len;
    while (i > 0) {
        i -= 1;
        if (marks[i].kind != .output_start) continue;
        for (marks[i + 1 ..]) |later| switch (later.kind) {
            .output_end => return .{ .start = marks[i].row, .end = later.row, .exit_code = later.exit_code },
            .prompt_start => return .{ .start = marks[i].row, .end = later.row, .exit_code = null },
            else => {},
        };
        return .{ .start = marks[i].row, .end = end_row, .exit_code = null, .state = .running };
    }
    return null;
}

pub fn commandOutputRangeAt(marks: []const CommandMark, top_row: usize, end_row: usize) ?CommandOutputRange {
    var cmd_idx: ?usize = null;
    var first_idx: ?usize = null;
    for (marks, 0..) |mark, i| {
        if (mark.kind != .prompt_start) continue;
        if (first_idx == null) first_idx = i;
        if (mark.top <= top_row) cmd_idx = i;
    }
    const start_i = cmd_idx orelse first_idx orelse return null;
    var output_start: ?usize = null;
    for (marks[start_i + 1 ..]) |m| switch (m.kind) {
        .output_start => output_start = m.row,
        .output_end => if (output_start) |s| return .{ .start = s, .end = m.row, .exit_code = m.exit_code },
        .prompt_start => return if (output_start) |s|
            .{ .start = s, .end = m.row, .exit_code = null }
        else
            null,
        else => {},
    };
    return if (output_start) |s| .{ .start = s, .end = end_row, .exit_code = null, .state = .running } else null;
}

/// print a stream of encoded lines into `screen`
fn replay(self: *Terminal, screen: *Screen, text: []const u8) !void {
    const saved = .{ self.back_screen, self.mode, self.dirty, self.charset_g0, self.charset_g1, self.charset_shifted };
    defer self.back_screen, self.mode, self.dirty, self.charset_g0, self.charset_g1, self.charset_shifted = saved;
    self.back_screen = screen;
    self.mode = .{};
    self.charset_g0 = .ascii;
    self.charset_g1 = .ascii;
    self.charset_shifted = false;
    var parser: Parser = .{ .buf = .init(self.allocator) };
    defer parser.buf.deinit();
    _ = self.processOutput(&parser, text, @ptrCast(self), ignoreTerminalEvent, true) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

/// triple buffer of screens
const Frames = struct {
    screens: [3]Screen,
    rows: u16,
    scroll_offsets: [3]usize = @splat(0),
    frame_rows: [3]u16 = @splat(0),
    top_rows: [3]u8 = @splat(0),
    histories: [3]usize = @splat(0),
    writer: u8 = 0,
    reader: u8 = 1,
    shared: std.atomic.Value(u8) = .init(2),

    const fresh: u8 = 4;
    const index: u8 = 3;

    fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !Frames {
        var screens: [3]Screen = undefined;
        var count: usize = 0;
        errdefer for (screens[0..count]) |*screen| screen.deinit(allocator);
        while (count < screens.len) : (count += 1) screens[count] = try .init(allocator, cols, rows + max_top_rows);
        return .{ .screens = screens, .rows = rows };
    }

    fn deinit(self: *Frames, allocator: std.mem.Allocator) void {
        for (&self.screens) |*screen| screen.deinit(allocator);
    }

    fn resize(self: *Frames, allocator: std.mem.Allocator, cols: u16, rows: u16) !void {
        const new: Frames = try .init(allocator, cols, rows);
        self.deinit(allocator);
        self.* = new;
    }

    fn back(self: *Frames) *Screen {
        return &self.screens[self.writer];
    }

    pub fn front(self: *Frames) *Screen {
        return &self.screens[self.reader];
    }

    fn publish(self: *Frames) bool {
        const old = self.shared.swap(self.writer | fresh, .acq_rel);
        self.writer = old & index;
        return old & fresh == 0;
    }

    fn acquire(self: *Frames) void {
        if (self.shared.load(.acquire) & fresh == 0) return;
        self.reader = self.shared.swap(self.reader, .acq_rel) & index;
    }
};

pub const PublishMode = enum { if_due, now };
pub const Published = union(enum) { clean, pending: u64, published };

pub fn publish(self: *Terminal, mode: PublishMode, context: *Event.HandlerContext, handle_event: Event.Handler) !Published {
    self.back_mutex.lockUncancelable(self.io);
    defer self.back_mutex.unlock(self.io);
    return self.publishLocked(mode, context, handle_event);
}

fn publishLocked(self: *Terminal, mode: PublishMode, context: *Event.HandlerContext, handle_event: Event.Handler) !Published {
    if (mode == .if_due and !self.dirty) return .clean;
    if (self.mode.sync) {
        if (!self.syncExpired()) return .{ .pending = self.frame_time_us };
        log.debug("synchronized update expired after {d}ms; resuming", .{sync_timeout_ms});
        self.mode.sync = false;
    }
    const now = root.get_now().toMicroseconds();
    if (mode == .if_due) {
        const input_delay = @min(self.input_delay_us, self.frame_time_us);
        const dirty_for: u64 = @intCast(@max(now - self.dirty_since_us, 0));
        if (dirty_for < input_delay) return .{ .pending = input_delay - dirty_for };
        if (now >= self.last_publish_us) {
            const since_publish: u64 = @intCast(now - self.last_publish_us);
            if (since_publish < self.frame_time_us) return .{ .pending = self.frame_time_us - since_publish };
        }
    }
    var scroll_offset: usize = 0;
    var history: usize = 0;
    var top_rows: usize = 0;
    if (self.back_screen == &self.back_screen_pri) {
        history = self.back_screen_pri.historySize();
        scroll_offset = self.scrollOffset();
        if (scroll_offset > history) {
            _ = self.scroll_offset.cmpxchgStrong(scroll_offset, history, .acq_rel, .acquire);
            scroll_offset = history;
        }
        self.history_rows.store(history, .release);
        top_rows = @min(self.want_top_rows.load(.acquire), history - scroll_offset);
    }
    const rows: usize = @as(usize, self.back_screen.height) + top_rows;
    try self.copyView(self.frames.back(), scroll_offset + top_rows, rows);
    self.frames.scroll_offsets[self.frames.writer] = scroll_offset;
    self.frames.frame_rows[self.frames.writer] = @intCast(rows);
    self.frames.top_rows[self.frames.writer] = @intCast(top_rows);
    self.frames.histories[self.frames.writer] = history;
    self.dirty = false;
    self.last_publish_us = now;
    if (self.frames.publish()) try handle_event(context, .redraw);
    return .published;
}

fn copyView(self: *Terminal, frame: *Screen, scroll_offset: usize, height: usize) !void {
    const allocator = self.allocator;
    const back = self.back_screen;
    try frame.cursor.copyFrom(back.cursor, allocator);
    const hot_history = back.hotHistorySize();
    if (back != &self.back_screen_pri or scroll_offset <= hot_history) {
        self.dropColdView();
        return back.copyRowsTo(allocator, frame, back.visible_top -| scroll_offset, 0, height);
    }
    const cold_rows = back.coldRows();
    const back_rows = @min(scroll_offset - hot_history, cold_rows);
    const from_cold = @min(height, back_rows);
    const view = try self.coldView(cold_rows - back_rows, from_cold) orelse
        return back.copyRowsTo(allocator, frame, back.cold_overlap, 0, height);
    const available = @min(from_cold, view.rows);
    view.screen.copyRowsTo(allocator, frame, view.screen_row, 0, available);
    back.copyRowsTo(allocator, frame, back.cold_overlap, available, height - available);
}

pub fn draw(
    self: *Terminal,
    win: vaxis.Window,
    focused: bool,
) !void {
    // Use app-overridden colour if set, otherwise fall back to theme colour.
    const default_fg: vaxis.Cell.Color = .{ .rgb = self.app_fg_color orelse self.fg_color };
    const default_bg: vaxis.Cell.Color = .{ .rgb = self.app_bg_color orelse self.bg_color };
    self.frames.acquire();
    const front = self.frames.front();
    const rows = self.frames.frame_rows[self.frames.reader];

    var row: u16 = 0;
    while (row < rows) : (row += 1) {
        var col: u16 = 0;
        while (col < front.width) {
            const cell = front.readCell(col, row) orelse continue;
            var out = cell;
            if (out.style.fg == .default) out.style.fg = default_fg;
            if (out.style.bg == .default) out.style.bg = default_bg;
            win.writeCell(col, row, out);
            col += @max(cell.char.width, 1);
        }
    }

    if (self.mode.cursor) {
        const cur_col = front.cursor.col;
        const live_row = front.cursor.row;
        const visual_row = @as(usize, live_row) + self.frames.scroll_offsets[self.frames.reader] +
            self.frames.top_rows[self.frames.reader];
        const visible: ?u16 = if (visual_row < rows)
            @intCast(visual_row)
        else
            null;
        if (visible) |cur_row| {
            const shape: vaxis.Cell.CursorShape = if (focused) front.cursor.shape else .unfocused;
            win.setCursorShape(shape);
            win.showCursor(cur_col, cur_row);
        }
    }
}

pub fn setTopRows(self: *Terminal, want: u8) bool {
    const n = @min(want, max_top_rows);
    return self.want_top_rows.swap(n, .acq_rel) != n;
}

pub const max_top_rows = 2;

pub const FrameView = struct {
    history: usize,
    scroll_offset: usize,
    top_rows: u8,
    rows: u16,
};

pub fn frameView(self: *const Terminal) FrameView {
    const i = self.frames.reader;
    return .{
        .history = self.frames.histories[i],
        .scroll_offset = self.frames.scroll_offsets[i],
        .top_rows = self.frames.top_rows[i],
        .rows = self.frames.frame_rows[i],
    };
}

/// adjust the scrollback view
/// returns true if the offset changed
pub fn scroll(self: *Terminal, delta: i32) bool {
    if (self.back_screen != &self.back_screen_pri) return false;
    const history = self.history_rows.load(.acquire);
    const offset = self.scrollOffset();
    const new_offset: usize = if (delta > 0)
        @min(history, offset + @as(usize, @intCast(delta)))
    else
        offset -| @as(usize, @intCast(-@as(i64, delta)));
    if (new_offset == offset) return false;
    self.setScrollOffset(new_offset);
    return true;
}

/// return to the live view
/// returns true if the offset changed
pub fn scrollToBottom(self: *Terminal) bool {
    if (self.scrollOffset() == 0) return false;
    self.setScrollOffset(0);
    return true;
}

pub fn isAltScreen(self: *const Terminal) bool {
    return self.back_screen == &self.back_screen_alt;
}

pub fn shellState(self: *Terminal) Screen.ShellState {
    if (self.back_screen != &self.back_screen_pri)
        return .running;
    return self.back_screen_pri.shellState();
}

pub fn promptClick(self: *Terminal, col: u16, row: u16, implicit_line: bool) bool {
    const move: ?i32 = blk: {
        self.back_mutex.lockUncancelable(self.io);
        defer self.back_mutex.unlock(self.io);
        if (self.back_screen != &self.back_screen_pri) return false;
        const back = &self.back_screen_pri;
        const prompt = back.currentPrompt() orelse return false;
        if (back.visible_top + row < prompt.start.row) return false;
        break :blk switch (prompt.start.click) {
            .events => null,
            .keys => back.promptClickMove(prompt.input, row, col) orelse return false,
            .none => if (implicit_line)
                back.promptClickMove(prompt.input, row, col) orelse return false
            else
                return false,
        };
    };
    const pty_writer = self.get_pty_writer();
    defer pty_writer.flush() catch {};
    const steps = move orelse {
        pty_writer.print("\x1b[<0;{d};{d}M", .{ @as(u32, col) + 1, @as(u32, row) + 1 }) catch return false;
        return true;
    };
    const arrow: vaxis.Key = .{ .codepoint = if (steps < 0) vaxis.Key.left else vaxis.Key.right };
    for (0..@abs(steps)) |_| for ([_]key.Event{ .press, .release }) |event|
        self.writeKey(pty_writer, arrow, event) catch return false;
    return true;
}

pub fn update(self: *Terminal, event: InputEvent) !void {
    switch (event) {
        .key_press => |k| try self.encodeKey(k, .press),
        .key_repeat => |k| try self.encodeKey(k, .repeat),
        .key_release => |k| try self.encodeKey(k, .release),
        .mouse => |m| {
            if (self.mode.mouse == .none) return;
            // Ignore motion events unless the mode tracks them
            switch (m.type) {
                .motion => if (self.mode.mouse != .any_event) return,
                .drag => if (self.mode.mouse == .x10 or self.mode.mouse == .normal) return,
                .release => if (self.mode.mouse == .x10) return,
                .press => {},
            }
            const pty_writer = self.get_pty_writer();
            defer pty_writer.flush() catch {};
            try mouse.encode(pty_writer, m, self.mode.mouse_sgr, self.mode.mouse_pixel, self.cell_pixel_w, self.cell_pixel_h);
        },
    }
}

fn encodeKey(self: *Terminal, k: vaxis.Key, event: key.Event) !void {
    const pty_writer = self.get_pty_writer();
    defer pty_writer.flush() catch {};
    try self.writeKey(pty_writer, k, event);
}

fn writeKey(self: *Terminal, writer: *std.Io.Writer, k: vaxis.Key, event: key.Event) !void {
    if (self.win32InputActive()) return win32_key.encode(writer, k, event);
    try key.encode(writer, k, event, self.back_screen.csi_u_flags, self.mode.cursor_keys_app, self.modify_other_keys);
}

/// ConPTY always enables win32-input-mode, but kitty flags pushed by an application
/// behind it (e.g. over ssh) take precedence.
fn win32InputActive(self: *const Terminal) bool {
    return self.mode.win32_input and @as(u5, @bitCast(self.back_screen.csi_u_flags)) == 0;
}

/// True when the running application wants every key event, modifier keys included:
/// kitty keyboard "report all keys as escape codes" or win32-input-mode.
pub fn wantsAllKeys(self: *const Terminal) bool {
    return self.win32InputActive() or self.back_screen.csi_u_flags.report_all_as_ctl_seqs;
}

/// POSIX only: returns the pty master fd for use by the pty actor read loop.
pub fn ptyFd(self: *const Terminal) std.posix.fd_t {
    if (is_windows) @compileError("ptyFd() is not available on Windows; use ptyOutputHandle()");
    return self.pty.pty.handle;
}

/// Kill the foreground application.
pub fn killForeground(self: *Terminal) void {
    const pgrp: std.posix.pid_t = switch (builtin.os.tag) {
        .linux => blk: {
            var p: std.os.linux.pid_t = undefined;
            if (std.os.linux.tcgetpgrp(self.ptyFd(), &p) != 0) {
                self.cmd.kill();
                return;
            }
            break :blk p;
        },
        .macos, .freebsd => blk: {
            const TIOCGPGRP: c_int = @bitCast(@as(u32, 0x40047477));
            var p: std.c.pid_t = undefined;
            if (std.posix.system.ioctl(self.ptyFd(), TIOCGPGRP, @intFromPtr(&p)) != 0) {
                self.cmd.kill();
                return;
            }
            break :blk p;
        },
        else => {
            self.cmd.kill();
            return;
        },
    };
    if (pgrp > 0) {
        // A negative pid targets the whole process group.
        std.posix.kill(-pgrp, std.posix.SIG.TERM) catch {};
    } else self.cmd.kill();
}

/// Windows only: returns the output pipe read HANDLE - transfers handle ownership
pub fn ptyOutputHandle(self: *Terminal) *anyopaque {
    if (!is_windows) @compileError("ptyOutputHandle() is not available on POSIX; use ptyFd()");
    return self.pty.outputHandle();
}

pub fn get_pty_writer(self: *Terminal) *std.Io.Writer {
    return &self.pty_writer.interface;
}

fn reply_writer(self: *Terminal) *std.Io.Writer {
    return if (self.osc52_reads > 0) &self.held_replies.writer else self.get_pty_writer();
}

pub fn processOutput(self: *Terminal, parser: *Parser, data: []const u8, context: *Event.HandlerContext, handle_event: Event.Handler, held_lock: bool) error{
    ReadFailed,
    WriteFailed,
    OutOfMemory,
    Canceled,
    TerminalHandlerFailed,
}!enum { exited, running } {
    var fixed_reader: std.Io.Reader = .fixed(data);
    const reader: *std.Io.Reader = &fixed_reader;

    if (!held_lock) try self.back_mutex.lock(self.io);
    defer if (!held_lock) self.back_mutex.unlock(self.io);

    while (true) {
        const event = parser.parseReader(reader) catch |e| switch (e) {
            error.EndOfStream => return .running, // partial sequence, wait for more data
            error.ReadFailed,
            error.OutOfMemory,
            => |e_| return e_,
        };

        if (!self.dirty) {
            self.dirty = true;
            self.dirty_since_us = root.get_now().toMicroseconds();
        }

        switch (event) {
            .print => |str| {
                const active_charset: Charset = if (self.charset_shifted) self.charset_g1 else self.charset_g0;
                var rest = str;
                while (rest.len > 0) {
                    if (active_charset == .ascii and rest[0] >= 0x20 and rest[0] < 0x7f) {
                        var n: usize = 1;
                        while (n < rest.len and rest[n] >= 0x20 and rest[n] < 0x7f) : (n += 1) {}
                        for (rest[0..n]) |*b| try self.back_screen.print(b[0..1], 1, self.mode.autowrap, self.mode.insert);
                        self.setLastPrinted(rest[n - 1 .. n]);
                        rest = rest[n..];
                        continue;
                    }
                    var iter = vaxis.unicode.graphemeIterator(rest);
                    const grapheme = iter.next() orelse break;
                    // the pty is untrusted and may deliver garbage, so check the cluster bounds
                    if (grapheme.len == 0 or grapheme.start + grapheme.len > rest.len) break;
                    const gr = grapheme.bytes(rest);
                    // TODO: use actual instead of .unicode
                    const w = vaxis.gwidth.gwidth(gr, .unicode);
                    if (active_charset == .dec_special and gr.len == 1) {
                        const mapped = decSpecialChar(gr[0]);
                        try self.back_screen.print(mapped, @truncate(w), self.mode.autowrap, self.mode.insert);
                        self.setLastPrinted(mapped);
                    } else {
                        try self.back_screen.print(gr, @truncate(w), self.mode.autowrap, self.mode.insert);
                        self.setLastPrinted(gr);
                    }
                    rest = rest[gr.len..];
                }
            },
            .c0 => |b| try self.handleC0(b, context, handle_event),
            .escape => |esc| {
                const final = esc[esc.len - 1];
                switch (final) {
                    'B', 'A' => {
                        // ESC ( B / ESC ) B  - designate US ASCII
                        // ESC ( A / ESC ) A  - designate UK ASCII (treat as ASCII)
                        if (esc.len >= 2) {
                            const slot = esc[esc.len - 2];
                            if (slot == '(')
                                self.charset_g0 = .ascii
                            else if (slot == ')')
                                self.charset_g1 = .ascii;
                        }
                    },
                    '0' => {
                        // ESC ( 0 / ESC ) 0  - designate DEC Special Character set
                        if (esc.len >= 2) {
                            const slot = esc[esc.len - 2];
                            if (slot == '(')
                                self.charset_g0 = .dec_special
                            else if (slot == ')')
                                self.charset_g1 = .dec_special;
                        }
                    },
                    // Index
                    'D' => try self.back_screen.index(),
                    // Next Line
                    'E' => {
                        try self.back_screen.index();
                        self.carriageReturn();
                    },
                    // Horizontal Tab Set
                    'H' => {
                        const already_set: bool = for (self.tab_stops.items) |ts| {
                            if (ts == self.back_screen.cursor.col) break true;
                        } else false;
                        if (already_set) continue;
                        try self.tab_stops.append(self.allocator, @truncate(self.back_screen.cursor.col));
                        std.mem.sort(u16, self.tab_stops.items, {}, std.sort.asc(u16));
                    },
                    // Reverse Index
                    'M' => try self.back_screen.reverseIndex(),
                    // DECSC - Save Cursor
                    '7' => self.saveCursor(),
                    // DECRC - Restore Cursor
                    '8' => self.restoreCursor(),
                    // DECKPAM - keypad application mode
                    '=' => self.mode.keypad_application = true,
                    // DECKPNM - keypad numeric mode
                    '>' => self.mode.keypad_application = false,
                    // ESC \ is ST (String Terminator) - a no-op at top level.
                    // Appears when ST is split from its OSC/APC across a read boundary.
                    '\\' => {},
                    // RIS - Reset to Initial State.
                    'c' => if (esc.len == 1) {
                        self.hardReset() catch |e| log.err("RIS reset failed: {}", .{e});
                        // Tell the widget the app colour overrides are gone.
                        try handle_event(context, .{ .color_change = .{ .fg = null, .bg = null, .cursor = null } });
                        self.osc_9_4_progress = .mapped;
                        try handle_event(context, .{ .program_status = .reset });
                    } else log.debug("unhandled escape: {s}", .{esc}),
                    else => log.debug("unhandled escape: {s}", .{esc}),
                }
            },
            .ss2 => |ss2| log.debug("unhandled ss2: {c}", .{ss2}),
            .ss3 => |ss3| log.debug("unhandled ss3: {c}", .{ss3}),
            .csi => |seq| {
                switch (seq.final) {
                    // Insert Character
                    '@' => {
                        // CSI Ps SP @ is SL (scroll left), not ICH
                        if (seq.intermediate != null) {
                            log.debug("unhandled CSI: {f}", .{seq});
                            continue;
                        }
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.insertCharacters(n);
                        self.invalidateSelectionCursorRow();
                    },
                    // Cursor up
                    'A', 'k' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorUp(delta);
                    },
                    // Cursor Down
                    'B' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorDown(delta);
                    },
                    // Cursor Right
                    'C' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorRight(delta);
                    },
                    // Cursor Left
                    'D', 'j' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorLeft(delta);
                    },
                    // Cursor Next Line
                    'E' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorDown(delta);
                        self.carriageReturn();
                    },
                    // Cursor Previous Line
                    'F' => {
                        var iter = seq.iterator(u16);
                        const delta = iter.next() orelse 1;
                        self.back_screen.cursorUp(delta);
                        self.carriageReturn();
                    },
                    // Horizontal Position Absolute
                    'G', '`' => {
                        var iter = seq.iterator(u16);
                        const col = iter.next() orelse 1;
                        self.back_screen.cursor.col = col -| 1;
                        if (self.back_screen.cursor.col < self.back_screen.scrolling_region.left)
                            self.back_screen.cursor.col = self.back_screen.scrolling_region.left;
                        if (self.back_screen.cursor.col > self.back_screen.scrolling_region.right)
                            self.back_screen.cursor.col = self.back_screen.scrolling_region.right;
                        self.back_screen.cursor.pending_wrap = false;
                    },
                    // Cursor Absolute Position
                    // Depends on origin mode (DECOM).
                    'H', 'f' => {
                        var iter = seq.iterator(u16);
                        const row = iter.next() orelse 1;
                        const col = iter.next() orelse 1;
                        const sr = self.back_screen.scrolling_region;
                        if (self.mode.origin) {
                            self.back_screen.cursor.row = @min(sr.top +| (row -| 1), sr.bottom);
                            self.back_screen.cursor.col = @min(sr.left +| (col -| 1), sr.right);
                        } else {
                            self.back_screen.cursor.row = @min(row -| 1, self.back_screen.height -| 1);
                            self.back_screen.cursor.col = @min(col -| 1, self.back_screen.width -| 1);
                        }
                        self.back_screen.cursor.pending_wrap = false;
                    },
                    // Cursor Horizontal Tab
                    'I' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        self.horizontalTab(n);
                    },
                    // Erase In Display
                    'J' => {
                        // TODO: selective erase (private_marker == '?')
                        var iter = seq.iterator(u16);
                        const kind = iter.next() orelse 0;
                        switch (kind) {
                            0 => {
                                self.back_screen.eraseBelow();
                                self.back_screen.invalidateSelectionRows(self.back_screen.cursor.row, self.back_screen.height -| 1);
                            },
                            1 => {
                                self.back_screen.eraseAbove();
                                self.back_screen.invalidateSelectionRows(0, self.back_screen.cursor.row);
                            },
                            2 => {
                                self.back_screen.eraseAll();
                                self.invalidateSelection();
                            },
                            3 => {
                                if (self.clear_scrollback) {
                                    self.back_screen_pri.clearHistory(self.allocator);
                                    self.invalidateSelection();
                                    self.setScrollOffset(0);
                                    self.dropColdView();
                                }
                            },
                            else => {},
                        }
                    },
                    // Erase in Line
                    'K' => {
                        // TODO: selective erase (private_marker == '?')
                        var iter = seq.iterator(u8);
                        const ps = iter.next() orelse 0;
                        switch (ps) {
                            0 => self.back_screen.eraseRight(),
                            1 => self.back_screen.eraseLeft(),
                            2 => self.back_screen.eraseLine(),
                            else => continue,
                        }
                        self.invalidateSelectionCursorRow();
                    },
                    // Insert Lines
                    'L' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.insertLine(n);
                    },
                    // Delete Lines
                    'M' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.deleteLine(n);
                    },
                    // Delete Character
                    'P' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.deleteCharacters(n);
                        self.invalidateSelectionCursorRow();
                    },
                    // Scroll Up
                    'S' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.scrollUp(n);
                    },
                    // Scroll Down
                    'T' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        try self.back_screen.scrollDown(n);
                    },
                    // Tab Control
                    'W' => {
                        if (seq.private_marker) |pm| {
                            if (pm != '?') continue;
                            var iter = seq.iterator(u16);
                            const n = iter.next() orelse continue;
                            if (n != 5) continue;
                            try self.resetTabStops();
                        }
                    },
                    // ECH - erase Ps characters from the cursor onwards, without
                    // moving it. Ps of 0 selects the default of 1.
                    'X' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        self.back_screen.eraseCharacters(@max(n, 1));
                        self.invalidateSelectionCursorRow();
                    },
                    'Z' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        self.horizontalBackTab(n);
                    },
                    // Cursor Horizontal Position Relative
                    'a' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        self.back_screen.cursor.pending_wrap = false;
                        const max_end = if (self.mode.origin)
                            self.back_screen.scrolling_region.right
                        else
                            self.back_screen.width -| 1;
                        self.back_screen.cursor.col = @min(
                            self.back_screen.cursor.col +| @max(n, 1),
                            max_end,
                        );
                    },
                    // REP - Repeat the last printed graphic character Ps times.
                    'b' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        const last = self.lastPrinted();
                        if (last.len == 0) continue;
                        // TODO: use actual instead of .unicode
                        const w = vaxis.gwidth.gwidth(last, .unicode);
                        var i: usize = 0;
                        while (i < n) : (i += 1) {
                            try self.back_screen.print(last, @truncate(w), self.mode.autowrap, self.mode.insert);
                        }
                    },
                    // Device Attributes
                    'c' => {
                        const pty_writer = self.reply_writer();
                        defer pty_writer.flush() catch {};
                        if (seq.private_marker) |pm| {
                            switch (pm) {
                                // Secondary
                                '>' => try pty_writer.writeAll("\x1B[>1;69;0c"),
                                '=' => try pty_writer.writeAll("\x1BP!|00000000\x1B\\"),
                                else => log.debug("unhandled CSI: {f}", .{seq}),
                            }
                        } else {
                            // Primary
                            try pty_writer.writeAll("\x1B[?62;22c");
                        }
                    },
                    // Cursor Vertical Position Absolute
                    'd' => {
                        self.back_screen.cursor.pending_wrap = false;
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        const max = if (self.mode.origin)
                            self.back_screen.scrolling_region.bottom
                        else
                            self.back_screen.height -| 1;
                        self.back_screen.cursor.pending_wrap = false;
                        self.back_screen.cursor.row = @min(
                            max,
                            n -| 1,
                        );
                    },
                    // Cursor Vertical Position Relative
                    'e' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 1;
                        self.back_screen.cursor.pending_wrap = false;
                        self.back_screen.cursor.row = @min(
                            self.back_screen.cursor.row +| @max(n, 1),
                            self.back_screen.height -| 1,
                        );
                    },
                    // Tab Clear
                    'g' => {
                        var iter = seq.iterator(u16);
                        const n = iter.next() orelse 0;
                        switch (n) {
                            0 => {
                                const current = try self.tab_stops.toOwnedSlice(self.allocator);
                                defer self.allocator.free(current);
                                self.tab_stops.clearRetainingCapacity();
                                for (current) |stop| {
                                    if (stop == self.back_screen.cursor.col) continue;
                                    try self.tab_stops.append(self.allocator, stop);
                                }
                            },
                            3 => self.tab_stops.clearAndFree(self.allocator),
                            else => log.debug("unhandled CSI: {f}", .{seq}),
                        }
                    },
                    'h', 'l' => {
                        const private = switch (seq.private_marker orelse 0) {
                            0 => false,
                            '?' => true,
                            else => {
                                log.debug("unhandled CSI: {f}", .{seq});
                                continue;
                            },
                        };
                        var iter = seq.iterator(u16);
                        while (iter.next()) |mode|
                            self.setMode(mode, private, seq.final == 'h');
                    },
                    'm' => {
                        if (seq.private_marker) |pm| switch (pm) {
                            // XTMODKEYS - CSI > Pp ; Pv m. Only modifyOtherKeys
                            // (Pp = 4) changes behaviour; other resources are
                            // accepted but not acted upon. Pv omitted resets to 0.
                            '>' => {
                                var iter = seq.iterator(u16);
                                const pp = iter.next() orelse 0;
                                const pv = iter.next() orelse 0;
                                if (pp == 4) self.modify_other_keys = @min(pv, 2);
                            },
                            // XTQMODKEYS - CSI ? Pp m -> reply CSI > Pp ; Pv m.
                            '?' => {
                                var iter = seq.iterator(u16);
                                const pp = iter.next() orelse 0;
                                const pv: u16 = if (pp == 4) self.modify_other_keys else 0;
                                const pty_writer = self.reply_writer();
                                defer pty_writer.flush() catch {};
                                try pty_writer.print("\x1b[>{d};{d}m", .{ pp, pv });
                            },
                            else => log.debug("unhandled CSI: {f}", .{seq}),
                        } else if (seq.intermediate == null) {
                            self.back_screen.sgr(seq);
                        } else log.debug("unhandled CSI: {f}", .{seq});
                    },
                    'n' => {
                        var iter = seq.iterator(u16);
                        const ps = iter.next() orelse 0;
                        if (seq.intermediate == null and seq.private_marker == null) {
                            const pty_writer = self.reply_writer();
                            defer pty_writer.flush() catch {};
                            switch (ps) {
                                5 => try pty_writer.writeAll("\x1b[0n"),
                                // CPR - Cursor Position Report
                                // Respects origin mode (DECOM)
                                6 => {
                                    const cur = self.back_screen.cursor;
                                    const sr = self.back_screen.scrolling_region;
                                    const row = if (self.mode.origin) cur.row -| sr.top else cur.row;
                                    const col = if (self.mode.origin) cur.col -| sr.left else cur.col;
                                    try pty_writer.print("\x1b[{d};{d}R", .{ row + 1, col + 1 });
                                },
                                else => log.debug("unhandled CSI: {f}", .{seq}),
                            }
                        } else if (seq.intermediate == null and (seq.private_marker orelse 0) == '?') {
                            switch (ps) {
                                // Color scheme query (CSI ? 996 n)
                                996 => try self.reportColorScheme(),
                                else => log.debug("unhandled CSI: {f}", .{seq}),
                            }
                        }
                    },
                    'p' => {
                        if (seq.intermediate) |int| {
                            switch (int) {
                                // DECRQM - Request Mode.
                                // `CSI Ps $ p` is ANSI. `CSI ? Ps $ p` is DEC private.
                                '$' => {
                                    const private = switch (seq.private_marker orelse 0) {
                                        0 => false,
                                        '?' => true,
                                        else => {
                                            log.debug("unhandled CSI: {f}", .{seq});
                                            continue;
                                        },
                                    };
                                    var iter = seq.iterator(u16);
                                    const ps = iter.next() orelse 0;
                                    const state = self.queryMode(ps, private);
                                    if (state == .not_recognized)
                                        log.debug("DECRQM for unimplemented mode: {s}{d}", .{
                                            if (private) "?" else "",
                                            ps,
                                        });
                                    const pty_writer = self.reply_writer();
                                    defer pty_writer.flush() catch {};
                                    try pty_writer.print("\x1b[{s}{d};{d}$y", .{
                                        if (private) "?" else "",
                                        ps,
                                        @backingInt(state),
                                    });
                                },
                                // DECSTR - Soft Terminal Reset (CSI ! p)
                                '!' => self.softReset(),
                                else => log.debug("unhandled CSI: {f}", .{seq}),
                            }
                        }
                    },
                    'q' => {
                        if (seq.intermediate) |int| {
                            switch (int) {
                                ' ' => {
                                    var iter = seq.iterator(u8);
                                    const shape = iter.next() orelse 0;
                                    if (shape <= @backingInt(vaxis.Cell.CursorShape.unfocused))
                                        self.back_screen.cursor.shape = @fromBackingInt(@intCast(shape));
                                },
                                else => {},
                            }
                        }
                        if (seq.private_marker) |pm| {
                            const pty_writer = self.reply_writer();
                            defer pty_writer.flush() catch {};
                            switch (pm) {
                                // XTVERSION - `<name> <version>` is the common form
                                '>' => try pty_writer.print(
                                    "\x1bP>|{s} {s}\x1B\\",
                                    .{ root.application_name, root.version_number },
                                ),
                                else => log.debug("unhandled CSI: {f}", .{seq}),
                            }
                        }
                    },
                    'r' => {
                        if (seq.intermediate) |_| {
                            // TODO: XTRESTORE
                            continue;
                        }
                        if (seq.private_marker) |_| {
                            // TODO: DECCARA
                            continue;
                        }
                        // DECSTBM - Set Top and Bottom Margins.
                        var iter = seq.iterator(u16);
                        const height = self.back_screen.height;
                        const top_arg = iter.next() orelse 0;
                        const bottom_arg = iter.next() orelse 0;
                        const top = @min(if (top_arg == 0) 1 else top_arg, height) -| 1;
                        const bottom = @min(if (bottom_arg == 0) height else bottom_arg, height) -| 1;
                        if (bottom > top) {
                            self.back_screen.scrolling_region.top = top;
                            self.back_screen.scrolling_region.bottom = bottom;
                            self.homeCursor();
                        }
                    },
                    // SCOSC - Save Cursor (ANSI.SYS). CSI s is DECSLRM when
                    // left/right margin mode is enabled, which flow does not
                    // implement, so it always means save cursor here.
                    's' => self.saveCursor(),
                    // CSI ? u - query Kitty keyboard protocol flags; respond with 0 (not enabled)
                    // Kitty keyboard protocol
                    'u' => switch (seq.private_marker orelse 0) {
                        // SCORC - Restore Cursor (ANSI.SYS).
                        0 => self.restoreCursor(),
                        // CSI ? u - report the current kitty keyboard flags.
                        '?' => {
                            const pty_writer = self.reply_writer();
                            defer pty_writer.flush() catch {};
                            const f: u5 = @bitCast(self.back_screen.csi_u_flags);
                            try pty_writer.print("\x1b[?{d}u", .{f});
                        },
                        // CSI > flags u - push flags onto the stack.
                        '>' => {
                            var iter = seq.iterator(u16);
                            const flags: u5 = @truncate(iter.next() orelse 0);
                            self.back_screen.kittyPush(@bitCast(flags));
                        },
                        // CSI = flags ; mode u - set the current flags.
                        '=' => {
                            var iter = seq.iterator(u16);
                            const flags: u5 = @truncate(iter.next() orelse 0);
                            const mode: u8 = @truncate(iter.next() orelse 1);
                            self.back_screen.kittySet(@bitCast(flags), mode);
                        },
                        // CSI < number u - pop flags from the stack.
                        '<' => {
                            var iter = seq.iterator(u16);
                            self.back_screen.kittyPop(iter.next() orelse 1);
                        },
                        else => log.debug("unhandled CSI: {f}", .{seq}),
                    },
                    // DECRQCRA - Request Checksum of Rectangular Area.
                    // CSI Pid ; Pp ; Pt ; Pl ; Pb ; Pr * y (intermediate '*').
                    'y' => if ((seq.intermediate orelse 0) == '*')
                        self.reportRectChecksum(seq)
                    else
                        log.debug("unhandled CSI: {f}", .{seq}),
                    // CSI Ps t - XTWINOPS. Only the geometry reports are
                    // implemented; the window manipulation ops (resize/move/
                    // iconify) are widely ignored.
                    't' => {
                        var iter = seq.iterator(u16);
                        const ps = iter.next() orelse 0;
                        switch (ps) {
                            14, 16, 18 => {
                                const rows = self.back_screen.height;
                                const cols = self.back_screen.width;
                                const pty_writer = self.reply_writer();
                                defer pty_writer.flush() catch {};
                                switch (ps) {
                                    // Text area size in pixels.
                                    14 => try pty_writer.print("\x1b[4;{d};{d}t", .{
                                        self.cell_pixel_h *| rows,
                                        self.cell_pixel_w *| cols,
                                    }),
                                    // Cell size in pixels.
                                    16 => try pty_writer.print("\x1b[6;{d};{d}t", .{
                                        self.cell_pixel_h,
                                        self.cell_pixel_w,
                                    }),
                                    // Text area size in cells.
                                    18 => try pty_writer.print("\x1b[8;{d};{d}t", .{ rows, cols }),
                                    else => unreachable,
                                }
                            },
                            // Push the current title onto the title stack.
                            22 => {
                                const max_depth = 10;
                                if (self.title_stack.items.len >= max_depth) {
                                    const oldest = self.title_stack.orderedRemove(0);
                                    self.allocator.free(oldest);
                                }
                                const saved = try self.allocator.dupe(u8, self.title.items);
                                errdefer self.allocator.free(saved);
                                try self.title_stack.append(self.allocator, saved);
                            },
                            // Pop and restore the title from the title stack.
                            23 => {
                                if (self.title_stack.pop()) |saved| {
                                    defer self.allocator.free(saved);
                                    self.title.clearRetainingCapacity();
                                    try self.title.appendSlice(self.allocator, saved);
                                    try handle_event(context, .{ .title_change = self.title.items });
                                }
                            },
                            else => log.debug("unhandled XTWINOPS: {f}", .{seq}),
                        }
                    },
                    else => log.debug("unhandled CSI: {f}", .{seq}),
                }
            },
            .osc => |osc| {
                const sep = std.mem.indexOfScalar(u8, osc, ';');
                const ps = std.fmt.parseUnsigned(u16, osc[0 .. sep orelse osc.len], 10) catch {
                    log.debug("unhandled osc: {s}", .{osc});
                    continue;
                };
                const rest = if (sep) |s| osc[s + 1 ..] else "";
                switch (ps) {
                    // OSC 0 - set icon name and window title
                    // OSC 2 - set window title
                    // We have no separate icon name, so both just set the title.
                    0, 2 => {
                        self.title.clearRetainingCapacity();
                        try self.title.appendSlice(self.allocator, rest);
                        try handle_event(context, .{ .title_change = self.title.items });
                    },
                    7 => {
                        // OSC 7 ; <scheme> <hostname> <path>
                        // Supported schemes:
                        //   file://hostname/path  (IETF RFC 8089, used by most shells)
                        //   kitty-shell-cwd://hostname/path  (Kitty terminal extension)
                        // In both cases we want everything from the first '/' that
                        // begins the absolute path, percent-decoding as we go.
                        const after_semi = rest;
                        const schemes = [_][]const u8{ "file://", "kitty-shell-cwd://" };
                        const after_scheme = for (schemes) |scheme| {
                            if (std.mem.startsWith(u8, after_semi, scheme))
                                break after_semi[scheme.len..];
                        } else {
                            log.debug("unknown OSC 7 format: {s}", .{osc});
                            continue;
                        };
                        // Skip the hostname (everything up to the next '/').
                        const path_start = std.mem.indexOfScalar(u8, after_scheme, '/') orelse {
                            log.debug("unknown OSC 7 format: {s}", .{osc});
                            continue;
                        };
                        const enc = after_scheme[path_start..];
                        self.working_directory.clearRetainingCapacity();
                        var i: usize = 0;
                        while (i < enc.len) : (i += 1) {
                            const b = if (enc[i] == '%' and i + 3 <= enc.len) blk: {
                                defer i += 2;
                                break :blk std.fmt.parseUnsigned(u8, enc[i + 1 .. i + 3], 16) catch |e| switch (e) {
                                    error.Overflow, error.InvalidCharacter => {
                                        log.debug("unknown OSC 7 format: {s}", .{osc});
                                        continue;
                                    },
                                };
                            } else enc[i];
                            try self.working_directory.append(self.allocator, b);
                        }
                        try handle_event(context, .{ .pwd_change = self.working_directory.items });
                    },
                    // OSC 8 ; <params> ; <uri>
                    // Hyperlink. Stores the URI on the back-screen cursor so
                    // subsequently written cells inherit it. An empty URI
                    // closes the active hyperlink. The optional `id=...`
                    // param (in colon-separated `key=value` pairs) groups
                    // disjoint runs into one logical hyperlink.
                    8 => {
                        const after_semi = rest;
                        const second_semi = std.mem.indexOfScalar(u8, after_semi, ';') orelse {
                            log.debug("unhandled osc: {s}", .{osc});
                            continue;
                        };
                        const params = after_semi[0..second_semi];
                        const uri = after_semi[second_semi + 1 ..];
                        self.back_screen.cursor.uri.clearRetainingCapacity();
                        self.back_screen.cursor.uri_id.clearRetainingCapacity();
                        if (uri.len > 0) {
                            try self.back_screen.cursor.uri.appendSlice(self.allocator, uri);
                            var it = std.mem.tokenizeScalar(u8, params, ':');
                            while (it.next()) |kv| {
                                if (std.mem.startsWith(u8, kv, "id=")) {
                                    try self.back_screen.cursor.uri_id.appendSlice(self.allocator, kv[3..]);
                                    break;
                                }
                            }
                        }
                    },
                    // OSC 9 ; 4 ; <state> ; <progress>
                    // ConEmu progress report, mapped to the root program status record
                    // until the first OSC 7501 report. Other OSC 9 (notifications) are ignored.
                    9 => if (self.osc_9_4_progress == .mapped and std.mem.startsWith(u8, rest, "4;")) {
                        if (ProgramStatus.from_osc_9_4(rest[2..])) |report|
                            try handle_event(context, .{ .program_status = .{ .report = report } });
                    },
                    // OSC 7501 ; key=value:key=value - program status report
                    // OSC 7501 ; ? - feature query
                    7501 => if (ProgramStatus.is_query(rest)) {
                        const pty_writer = self.reply_writer();
                        defer pty_writer.flush() catch {};
                        try pty_writer.writeAll(ProgramStatus.feature_reply);
                    } else if (ProgramStatus.parse(rest, &self.program_status_text)) |report| {
                        self.osc_9_4_progress = .ignored;
                        try handle_event(context, .{ .program_status = .{ .report = report } });
                    },
                    // OSC 4 - set or query a palette colour.
                    // Payload is one or more `<index> ; <spec|?>` pairs. A "?"
                    // spec is a query, answered with the current entry; any
                    // other spec sets the entry.
                    4 => {
                        var it = std.mem.splitScalar(u8, rest, ';');
                        while (it.next()) |idx_str| {
                            const spec = it.next() orelse break;
                            const idx = std.fmt.parseUnsigned(u8, idx_str, 10) catch continue;
                            if (std.mem.eql(u8, spec, "?")) {
                                const c = self.palette[idx];
                                const pty_writer = self.reply_writer();
                                defer pty_writer.flush() catch {};
                                try pty_writer.print(
                                    "\x1B]4;{d};rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1B\\",
                                    .{ idx, c[0], c[0], c[1], c[1], c[2], c[2] },
                                );
                            } else if (parseOscRgb(spec)) |rgb| {
                                self.palette[idx] = rgb;
                                self.palette_modified = true;
                            }
                        }
                    },
                    // OSC 104 - reset entire palette, or individual colours.
                    104 => {
                        if (rest.len == 0) {
                            self.palette = self.palette_default;
                            self.palette_modified = false;
                        } else {
                            var it = std.mem.splitScalar(u8, rest, ';');
                            while (it.next()) |idx_str| {
                                const idx = std.fmt.parseUnsigned(u8, idx_str, 10) catch continue;
                                self.palette[idx] = self.palette_default[idx];
                            }
                        }
                    },
                    // OSC 10 - foreground colour set or query
                    10 => {
                        const val = rest;
                        if (std.mem.eql(u8, val, "?")) {
                            const c = self.app_fg_color orelse self.fg_color;
                            const pty_writer = self.reply_writer();
                            defer pty_writer.flush() catch {};
                            try pty_writer.print(
                                "\x1B]10;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1B\\",
                                .{ c[0], c[0], c[1], c[1], c[2], c[2] },
                            );
                        } else {
                            self.app_fg_color = parseOscRgb(val);
                            try handle_event(context, .{ .color_change = .{
                                .fg = self.app_fg_color,
                                .bg = self.app_bg_color,
                                .cursor = self.app_cursor_color,
                            } });
                        }
                    },
                    // OSC 11 - background colour set or query
                    11 => {
                        const val = rest;
                        if (std.mem.eql(u8, val, "?")) {
                            const c = self.app_bg_color orelse self.bg_color;
                            const pty_writer = self.reply_writer();
                            defer pty_writer.flush() catch {};
                            try pty_writer.print(
                                "\x1B]11;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1B\\",
                                .{ c[0], c[0], c[1], c[1], c[2], c[2] },
                            );
                        } else {
                            self.app_bg_color = parseOscRgb(val);
                            try handle_event(context, .{ .color_change = .{
                                .fg = self.app_fg_color,
                                .bg = self.app_bg_color,
                                .cursor = self.app_cursor_color,
                            } });
                        }
                    },
                    // OSC 12 - cursor colour set or query
                    12 => {
                        const val = rest;
                        if (std.mem.eql(u8, val, "?")) {
                            if (self.app_cursor_color) |c| {
                                const pty_writer = self.reply_writer();
                                defer pty_writer.flush() catch {};
                                try pty_writer.print(
                                    "\x1B]12;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1B\\",
                                    .{ c[0], c[0], c[1], c[1], c[2], c[2] },
                                );
                            }
                        } else {
                            self.app_cursor_color = parseOscRgb(val);
                            try handle_event(context, .{ .color_change = .{
                                .fg = self.app_fg_color,
                                .bg = self.app_bg_color,
                                .cursor = self.app_cursor_color,
                            } });
                        }
                    },
                    // OSC 22 - set mouse pointer (cursor) shape.
                    // Format: 22 ; <name>  (CSS/X11 cursor name, e.g. "pointer",
                    // "text", "default"). An empty name resets to default.
                    22 => {
                        const shape = parsePointerShape(rest);
                        if (shape != self.pointer_shape) {
                            self.pointer_shape = shape;
                            try handle_event(context, .{ .pointer_shape_change = shape });
                        }
                    },
                    // OSC 52 - clipboard access
                    // Format: 52;<targets>;<base64data|?>
                    52 => try self.handleOsc52(rest, context, handle_event),
                    // OSC 110/111/112 - reset fg/bg/cursor colour to default
                    110 => {
                        self.app_fg_color = null;
                        try handle_event(context, .{ .color_change = .{
                            .fg = null,
                            .bg = self.app_bg_color,
                            .cursor = self.app_cursor_color,
                        } });
                    },
                    111 => {
                        self.app_bg_color = null;
                        try handle_event(context, .{ .color_change = .{
                            .fg = self.app_fg_color,
                            .bg = null,
                            .cursor = self.app_cursor_color,
                        } });
                    },
                    112 => {
                        self.app_cursor_color = null;
                        try handle_event(context, .{ .color_change = .{
                            .fg = self.app_fg_color,
                            .bg = self.app_bg_color,
                            .cursor = null,
                        } });
                    },
                    // OSC 133 ; <kind> [; <param> ...]
                    // Semantic prompt marks (FinalTerm/iTerm2 conventions).
                    // Only tracked on the primary back screen - alt-screen
                    // apps don't emit shell prompt structure.
                    133 => if (self.back_screen == &self.back_screen_pri) {
                        const after_semi = rest;
                        if (after_semi.len > 0) {
                            const kind: ?Screen.PromptMarkKind = switch (after_semi[0]) {
                                'A' => .prompt_start,
                                'B' => .input_start,
                                'C' => .output_start,
                                'D' => .output_end,
                                else => null,
                            };
                            if (kind) |k| {
                                var exit_code: ?i32 = null;
                                var click: Screen.PromptClick = .none;
                                var secondary: bool = false;
                                if (after_semi.len > 1 and after_semi[1] == ';') {
                                    var it = std.mem.tokenizeScalar(u8, after_semi[2..], ';');
                                    while (it.next()) |tok| {
                                        if (k == .output_end and exit_code == null) {
                                            if (std.fmt.parseInt(i32, tok, 10)) |v| {
                                                exit_code = v;
                                                continue;
                                            } else |_| {}
                                        }
                                        // k=s marks a secondary (PS2 continuation) prompt
                                        if (std.mem.eql(u8, tok, "k=s"))
                                            secondary = true;
                                        if (std.mem.eql(u8, tok, "click_events=1"))
                                            click = .events
                                        else if (std.mem.startsWith(u8, tok, "cl=") and click == .none)
                                            click = .keys;
                                    }
                                }
                                if (k == .prompt_start and secondary) continue;
                                if (self.back_screen_pri.addPromptMark(self.allocator, k, exit_code, click)) {
                                    if (k == .prompt_start)
                                        try handle_event(context, .{ .program_status = .prompt });
                                    try handle_event(context, .{
                                        .shell_state_change = self.back_screen_pri.shellState(),
                                    });
                                } else |e| log.warn("addPromptMark failed: {s}", .{@errorName(e)});
                            } else switch (after_semi[0]) {
                                // OSC 133 ; k ; ... - kitty shell-integration prompt-kind markers
                                'k' => {},
                                else => log.debug("unhandled osc: {s}", .{osc}),
                            }
                        }
                    },
                    else => log.debug("unhandled osc: {s}", .{osc}),
                }
            },
            .apc => |apc| log.debug("unhandled apc: {s}", .{apc}),
        }
    }
    return false;
}

inline fn handleC0(self: *Terminal, b: ansi.C0, context: anytype, handle_event: anytype) !void {
    switch (b) {
        .NUL, .SOH, .STX => {},
        .EOT => {},
        .ENQ => {},
        .BEL => try handle_event(context, .bell),
        .BS => self.back_screen.cursorLeft(1),
        .HT => self.horizontalTab(1),
        .LF, .VT, .FF => try self.back_screen.index(),
        .CR => self.carriageReturn(),
        .SO => self.charset_shifted = true, // Shift Out: activate G1
        .SI => self.charset_shifted = false, // Shift In: activate G0 (default)
        else => log.warn("unhandled C0: 0x{x}", .{@backingInt(b)}),
    }
}

fn resetTabStops(self: *Terminal) !void {
    self.tab_stops.clearRetainingCapacity();
    var col: u16 = 0;
    while (col < self.back_screen.width) : (col += 8) {
        try self.tab_stops.append(self.allocator, col);
    }
}

/// RIS (ESC c) - Reset to Initial State.
fn hardReset(self: *Terminal) !void {
    const w = self.back_screen_pri.width;
    const h = self.back_screen_pri.height;

    self.dropColdView();
    var new_pri = try initPrimary(self.allocator, w, h, self.scrollback_bytes);
    errdefer new_pri.deinit(self.allocator);
    const new_alt = try Screen.init(self.allocator, w, h);
    self.back_screen_pri.deinit(self.allocator);
    self.back_screen_pri = new_pri;
    self.back_screen_alt.deinit(self.allocator);
    self.back_screen_alt = new_alt;
    self.back_screen = &self.back_screen_pri;
    self.attachSelection();
    self.setScrollOffset(0);
    self.invalidateSelection();

    self.mode = .{};
    self.charset_g0 = .ascii;
    self.charset_g1 = .ascii;
    self.charset_shifted = false;
    self.saved_cursor_pri = null;
    self.saved_cursor_alt = null;
    self.modify_other_keys = 0;
    for (self.title_stack.items) |t| self.allocator.free(t);
    self.title_stack.clearRetainingCapacity();
    try self.resetTabStops();

    self.palette = self.palette_default;
    self.palette_modified = false;
    self.app_fg_color = null;
    self.app_bg_color = null;
    self.app_cursor_color = null;
    self.last_printed_len = 0;

    self.dirty = true;
}

/// DECSTR (CSI ! p) - Soft Terminal Reset.
fn softReset(self: *Terminal) void {
    self.mode.cursor_keys_app = false; // DECCKM -> normal
    self.mode.origin = false; // DECOM -> absolute
    self.mode.autowrap = true; // DECAWM -> flow power-on default
    self.mode.cursor = true; // DECTCEM -> visible
    self.mode.keypad_application = false; // DECNKM -> numeric
    self.charset_g0 = .ascii;
    self.charset_g1 = .ascii;
    self.charset_shifted = false;
    // DECSTR sets the saved cursor to home; clear the active screen's slot.
    self.savedCursorSlot().* = null;
    self.back_screen.cursor.visible = true;
    self.back_screen.cursor.style = .{}; // SGR -> default
    self.back_screen.cursor.pending_wrap = false;
    self.back_screen.scrolling_region = .{
        .top = 0,
        .bottom = self.back_screen.height -| 1,
        .left = 0,
        .right = self.back_screen.width -| 1,
    };
}

/// The state of a mode as reported by DECRPM in response to DECRQM.
pub const ModeState = enum(u8) {
    not_recognized = 0,
    set = 1,
    reset = 2,
    permanently_set = 3,
    permanently_reset = 4,
};

fn modeState(val: bool) ModeState {
    return if (val) .set else .reset;
}

/// DECRQM - report the current state of `mode`.
pub fn queryMode(self: *Terminal, mode: u16, private: bool) ModeState {
    if (!private) return switch (mode) {
        4 => modeState(self.mode.insert), // IRM
        else => .not_recognized,
    };
    return switch (mode) {
        1 => modeState(self.mode.cursor_keys_app), // DECCKM
        6 => modeState(self.mode.origin), // DECOM
        7 => modeState(self.mode.autowrap), // DECAWM
        9 => modeState(self.mode.mouse == .x10), // X10 mouse
        25 => modeState(self.mode.cursor), // DECTCEM
        1000 => modeState(self.mode.mouse == .normal),
        1002 => modeState(self.mode.mouse == .button_event),
        1003 => modeState(self.mode.mouse == .any_event),
        1006 => modeState(self.mode.mouse_sgr),
        1016 => modeState(self.mode.mouse_pixel),
        47, 1047, 1049 => modeState(self.back_screen == &self.back_screen_alt),
        1048 => modeState(self.savedCursorSlot().* != null),
        2004 => modeState(self.mode.bracketed_paste),
        2026 => modeState(self.mode.sync),
        2031 => modeState(self.mode.color_scheme_updates),
        2048 => modeState(self.mode.in_band_resize),
        9001 => modeState(self.mode.win32_input),
        1005, 1015 => .permanently_reset,
        else => .not_recognized,
    };
}

/// How long a synchronized update (DECSET 2026) may hold the display still.
const sync_timeout_ms = 1000;

fn syncExpired(self: *const Terminal) bool {
    const now = root.get_now().toMilliseconds();
    return now >= self.sync_deadline_ms or now < self.sync_deadline_ms - sync_timeout_ms;
}

/// DECSET/DECRST (private) and SM/RM (ANSI).
pub fn setMode(self: *Terminal, mode: u16, private: bool, val: bool) void {
    if (!private) {
        switch (mode) {
            4 => self.mode.insert = val, // IRM
            else => log.debug("unhandled ANSI mode: {d}", .{mode}),
        }
        return;
    }
    switch (mode) {
        1 => self.mode.cursor_keys_app = val,
        6 => { // Setting or resetting origin mode also homes the cursor
            self.mode.origin = val;
            self.homeCursor();
        },
        7 => self.mode.autowrap = val,
        9 => self.mode.mouse = if (val) .x10 else .none,
        1000 => self.mode.mouse = if (val) .normal else .none,
        1002 => self.mode.mouse = if (val) .button_event else .none,
        1003 => self.mode.mouse = if (val) .any_event else .none,
        1005 => {}, // UTF-8 mouse encoding - we use SGR instead, ignore
        1006 => self.mode.mouse_sgr = val,
        1016 => self.mode.mouse_pixel = val,
        1015 => {}, // URXVT mouse encoding - we use SGR instead, ignore
        25 => self.mode.cursor = val,
        // 47 - alternate screen buffer (no clear on exit).
        47 => self.switchScreen(val, false),
        // 1047 - alternate screen buffer; DECRESET clears the alt buffer first.
        1047 => self.switchScreen(val, true),
        // 1048 - save (set) / restore (reset) cursor, as DECSC/DECRC.
        1048 => if (val) self.saveCursor() else self.restoreCursor(),
        1049 => {
            const from = self.back_screen;
            const to = if (val) &self.back_screen_alt else &self.back_screen_pri;
            self.back_screen = to;
            if (from != to) self.invalidateSelection();
            // 1049 combines 1047 and 1048.
            if (val and from != to) {
                to.cursor.copyFrom(from.cursor, self.allocator) catch |e|
                    log.warn("cursor copy failed entering alt screen: {}", .{e});
                to.eraseAll();
            }
        },
        2004 => self.mode.bracketed_paste = val,
        9001 => self.mode.win32_input = val,
        2026 => {
            self.mode.sync = val;
            if (val) self.sync_deadline_ms = root.get_now().toMilliseconds() + sync_timeout_ms;
        },
        2031 => self.mode.color_scheme_updates = val,
        2048 => {
            self.mode.in_band_resize = val;
            if (val) self.reportSize() catch |e| log.warn("in band size report failed: {t}", .{e});
        },
        else => return,
    }
}

/// DECSET/DECRESET 47 and 1047: switch between the primary and alternate
/// screen buffers. Unlike 1049 these do not save/restore the cursor.
/// `clear_alt_on_exit` clears the alternate buffer when leaving it, the
/// only difference between 1047 and plain 47.
fn switchScreen(self: *Terminal, to_alt: bool, clear_alt_on_exit: bool) void {
    const target = if (to_alt) &self.back_screen_alt else &self.back_screen_pri;
    if (self.back_screen == target) return;
    self.invalidateSelection();
    if (!to_alt and clear_alt_on_exit) self.back_screen.eraseAll();
    target.cursor.copyFrom(self.back_screen.cursor, self.allocator) catch |e|
        log.warn("cursor copy failed switching screen: {}", .{e});
    self.back_screen = target;
}

/// The DECSC/SCOSC saved-cursor slot for the currently active screen.
fn savedCursorSlot(self: *Terminal) *?SavedCursor {
    return if (self.back_screen == &self.back_screen_alt)
        &self.saved_cursor_alt
    else
        &self.saved_cursor_pri;
}

/// DECSC (ESC 7) / SCOSC (CSI s): save the cursor position and the
/// attributes that travel with it into the active screen's slot.
fn saveCursor(self: *Terminal) void {
    const cursor = self.back_screen.cursor;
    self.savedCursorSlot().* = .{
        .row = cursor.row,
        .col = cursor.col,
        .pending_wrap = cursor.pending_wrap,
        .style = cursor.style,
        .charset_g0 = self.charset_g0,
        .charset_g1 = self.charset_g1,
        .charset_shifted = self.charset_shifted,
        .origin = self.mode.origin,
    };
}

/// DECRC (ESC 8) / SCORC (CSI u): restore the cursor saved by saveCursor for
/// the active screen. With nothing saved the spec says home the cursor and
/// reset attributes to defaults.
fn restoreCursor(self: *Terminal) void {
    const saved = self.savedCursorSlot().* orelse SavedCursor{};
    const screen = self.back_screen;
    screen.cursor.row = @min(saved.row, screen.height -| 1);
    screen.cursor.col = @min(saved.col, screen.width -| 1);
    screen.cursor.pending_wrap = saved.pending_wrap;
    screen.cursor.style = saved.style;
    self.charset_g0 = saved.charset_g0;
    self.charset_g1 = saved.charset_g1;
    self.charset_shifted = saved.charset_shifted;
    self.mode.origin = saved.origin;
}

/// DECRQCRA - Request Checksum of Rectangular Area
/// (CSI Pid ; Pp ; Pt ; Pl ; Pb ; Pr * y). Replies
/// `DCS Pid ! ~ <4 hex> ST` with the negated 16-bit sum of the character
/// codepoints in the rectangle. This is xterm's pre-#279 (DEC-compatible)
/// algorithm - characters only, no attribute weights. Coordinates are
/// 1-based inclusive.
fn reportRectChecksum(self: *Terminal, seq: ansi.CSI) void {
    var iter = seq.iterator(u16);
    const pid = iter.next() orelse 0;
    _ = iter.next(); // Pp (page) - ignored, flow has a single page
    const screen = self.back_screen;
    const top = rectCoord(iter.next(), 1, screen.height);
    const left = rectCoord(iter.next(), 1, screen.width);
    const bottom = rectCoord(iter.next(), screen.height, screen.height);
    const right = rectCoord(iter.next(), screen.width, screen.width);

    var sum: u32 = 0;
    var row: u16 = top;
    while (row <= bottom) : (row += 1) {
        var col: u16 = left;
        while (col <= right) : (col += 1) {
            const cell = screen.readCell(col - 1, row - 1) orelse continue;
            sum +%= graphemeCodepointSum(cell.char.grapheme);
        }
    }
    const checksum: u16 = @truncate(0 -% sum);

    const pty_writer = self.reply_writer();
    defer pty_writer.flush() catch |e| log.warn("DECRQCRA reply flush failed: {t}", .{e});
    pty_writer.print("\x1bP{d}!~{X:0>4}\x1b\\", .{ pid, checksum }) catch |e|
        log.warn("DECRQCRA reply failed: {t}", .{e});
}

/// Resolve one DECRQCRA rectangle coordinate: an omitted or zero parameter
/// means the default; the result is clamped to [1, max].
fn rectCoord(param: ?u16, default: u16, max: u16) u16 {
    const v = param orelse 0;
    const chosen = if (v == 0) default else v;
    return @max(1, @min(chosen, max));
}

/// Sum the Unicode codepoints of a cell's grapheme for DECRQCRA. An empty
/// cell counts as a blank (space).
fn graphemeCodepointSum(bytes: []const u8) u32 {
    if (bytes.len == 0) return ' ';
    var sum: u32 = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = bytes, .i = 0 };
    while (it.nextCodepoint()) |cp| sum += cp;
    return sum;
}

/// DSR color scheme report (CSI ? 997 ; Ps n): 1 = dark, 2 = light.
/// See https://github.com/contour-terminal/contour/blob/master/docs/vt-extensions/color-palette-update-notifications.md
fn reportColorScheme(self: *Terminal) !void {
    const pty_writer = self.reply_writer();
    defer pty_writer.flush() catch |e| log.warn("color scheme report flush failed: {t}", .{e});
    try pty_writer.print("\x1b[?997;{d}n", .{@backingInt(self.color_scheme)});
}

/// In band size report (CSI 48 ; rows ; cols ; height_px ; width_px t).
/// See https://gist.github.com/rockorager/e695fb2924d36b2bcf1fff4a3704bd83
fn reportSize(self: *Terminal) !void {
    const ws = self.winsizeForScreen();
    const pty_writer = self.reply_writer();
    defer pty_writer.flush() catch |e| log.warn("in band size report flush failed: {t}", .{e});
    try pty_writer.print("\x1b[48;{d};{d};{d};{d}t", .{ ws.rows, ws.cols, ws.y_pixel, ws.x_pixel });
}

pub fn setColorScheme(self: *Terminal, scheme: ColorScheme) void {
    if (self.color_scheme == scheme) return;
    self.color_scheme = scheme;
    if (self.mode.color_scheme_updates)
        self.reportColorScheme() catch |e| log.warn("color scheme report failed: {t}", .{e});
}

pub fn paste(self: *Terminal, text: []const u8) void {
    const pty_writer = self.get_pty_writer();
    defer pty_writer.flush() catch {};
    if (self.mode.bracketed_paste) pty_writer.writeAll("\x1b[200~") catch {};
    writePasteText(pty_writer, text) catch {};
    if (self.mode.bracketed_paste) pty_writer.writeAll("\x1b[201~") catch {};
}

/// Terminals send CR for a line end in pasted text, so convert CRLF and LF to CR.
fn writePasteText(writer: *std.Io.Writer, text: []const u8) error{WriteFailed}!void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |pos| {
        const line = if (pos > 0 and rest[pos - 1] == '\r') rest[0 .. pos - 1] else rest[0..pos];
        try writer.writeAll(line);
        try writer.writeByte('\r');
        rest = rest[pos + 1 ..];
    }
    try writer.writeAll(rest);
}

fn setLastPrinted(self: *Terminal, bytes: []const u8) void {
    if (bytes.len > self.last_printed_buf.len) {
        // just ignore long graphemes
        self.last_printed_len = 0;
        return;
    }
    @memcpy(self.last_printed_buf[0..bytes.len], bytes);
    self.last_printed_len = @intCast(bytes.len);
}

fn lastPrinted(self: *const Terminal) []const u8 {
    return self.last_printed_buf[0..self.last_printed_len];
}

fn cellPixelsOf(ws: Winsize) struct { w: u16, h: u16 } {
    return .{
        .w = if (ws.cols > 0) ws.x_pixel / ws.cols else 0,
        .h = if (ws.rows > 0) ws.y_pixel / ws.rows else 0,
    };
}

fn winsizeForScreen(self: *const Terminal) Winsize {
    const rows = self.back_screen_pri.height;
    const cols = self.back_screen_pri.width;
    return .{
        .rows = rows,
        .cols = cols,
        .x_pixel = self.cell_pixel_w *| cols,
        .y_pixel = self.cell_pixel_h *| rows,
    };
}

pub fn homeCursor(self: *Terminal) void {
    self.back_screen.cursor.pending_wrap = false;
    if (self.mode.origin) {
        self.back_screen.cursor.col = self.back_screen.scrolling_region.left;
        self.back_screen.cursor.row = self.back_screen.scrolling_region.top;
    } else {
        self.back_screen.cursor.col = 0;
        self.back_screen.cursor.row = 0;
    }
}

pub fn carriageReturn(self: *Terminal) void {
    self.back_screen.cursor.pending_wrap = false;
    self.back_screen.cursor.col = if (self.mode.origin)
        self.back_screen.scrolling_region.left
    else if (self.back_screen.cursor.col >= self.back_screen.scrolling_region.left)
        self.back_screen.scrolling_region.left
    else
        0;
}

pub fn horizontalTab(self: *Terminal, n: usize) void {
    // Get the current cursor position
    const col = self.back_screen.cursor.col;

    // Find desired final position
    var i: usize = 0;
    const final = for (self.tab_stops.items) |ts| {
        if (ts <= col) continue;
        i += 1;
        if (i == n) break ts;
    } else self.back_screen.width -| 1;

    // Move right the delta
    self.back_screen.cursorRight(final -| col);
}

pub fn horizontalBackTab(self: *Terminal, n: usize) void {
    const col = self.back_screen.cursor.col;
    // Walk left over tab stops strictly left of the cursor, up to n of them.
    // CBT ignores the left/right margin region and clamps at column 0.
    var target: u16 = 0;
    var remaining = n;
    var i = self.tab_stops.items.len;
    while (i > 0 and remaining > 0) {
        i -= 1;
        const ts = self.tab_stops.items[i];
        if (ts >= col) continue; // only stops strictly left of the cursor
        target = ts;
        remaining -= 1;
    }
    self.back_screen.cursor.col = target;
    self.back_screen.cursor.pending_wrap = false;
}

const xterm_palette_default: [256][3]u8 = blk: {
    var p: [256][3]u8 = undefined;
    for (xterm.colors, 0..) |c, i| {
        p[i] = .{ @intCast(c >> 16), @intCast((c >> 8) & 0xff), @intCast(c & 0xff) };
    }
    break :blk p;
};

/// Parse an X11 rgb: colour spec of the form "rgb:RRRR/GGGG/BBBB".
/// Returns the high byte of each 16-bit channel as [3]u8, or null on failure.
/// One `rgb:` component. Per the X colour spec each is 1-4 hex digits naming a
/// fraction of full scale, so the digit count sets the scale: `f`, `ff`, `fff`
/// and `ffff` are all fully saturated.
fn parseRgbComponent(s: []const u8) ?u8 {
    if (s.len == 0 or s.len > 4) return null;
    const v = std.fmt.parseUnsigned(u16, s, 16) catch return null;
    const scale: u32 = (@as(u32, 1) << @intCast(4 * s.len)) - 1;
    return @intCast((@as(u32, v) * 255 + scale / 2) / scale);
}

fn parseOscRgb(spec: []const u8) ?[3]u8 {
    // Accept both "rgb:RRRR/GGGG/BBBB" (16-bit) and "#RRGGBB" (8-bit) formats.
    if (std.mem.startsWith(u8, spec, "rgb:")) {
        const rest = spec[4..];
        var it = std.mem.splitScalar(u8, rest, '/');
        const rs = it.next() orelse return null;
        const gs = it.next() orelse return null;
        const bs = it.next() orelse return null;
        return .{
            parseRgbComponent(rs) orelse return null,
            parseRgbComponent(gs) orelse return null,
            parseRgbComponent(bs) orelse return null,
        };
    } else if (spec.len == 7 and spec[0] == '#') {
        const r = std.fmt.parseUnsigned(u8, spec[1..3], 16) catch return null;
        const g = std.fmt.parseUnsigned(u8, spec[3..5], 16) catch return null;
        const b = std.fmt.parseUnsigned(u8, spec[5..7], 16) catch return null;
        return .{ r, g, b };
    }
    return null;
}

/// Map an OSC 22 pointer-shape name (CSS/X11 cursor name) to one of the
/// shapes the renderer can display. Unknown names fall back to `.default`.
fn parsePointerShape(name: []const u8) vaxis.Mouse.Shape {
    const map = std.StaticStringMap(vaxis.Mouse.Shape).initComptime(.{
        // default arrow
        .{ "default", .default },
        .{ "arrow", .default },
        .{ "left_ptr", .default },
        // pointing hand (links, buttons)
        .{ "pointer", .pointer },
        .{ "hand", .pointer },
        .{ "hand1", .pointer },
        .{ "hand2", .pointer },
        .{ "pointing_hand", .pointer },
        // text / I-beam
        .{ "text", .text },
        .{ "xterm", .text },
        .{ "ibeam", .text },
        // help
        .{ "help", .help },
        .{ "question_arrow", .help },
        .{ "whats_this", .help },
        // busy
        .{ "progress", .progress },
        .{ "wait", .wait },
        .{ "watch", .wait },
        // horizontal resize
        .{ "ew-resize", .@"ew-resize" },
        .{ "col-resize", .@"ew-resize" },
        .{ "e-resize", .@"ew-resize" },
        .{ "w-resize", .@"ew-resize" },
        .{ "sb_h_double_arrow", .@"ew-resize" },
        // vertical resize
        .{ "ns-resize", .@"ns-resize" },
        .{ "row-resize", .@"ns-resize" },
        .{ "n-resize", .@"ns-resize" },
        .{ "s-resize", .@"ns-resize" },
        .{ "sb_v_double_arrow", .@"ns-resize" },
        // cell / crosshair
        .{ "cell", .cell },
        .{ "crosshair", .cell },
        .{ "plus", .cell },
        .{ "tcross", .cell },
    });
    return map.get(name) orelse .default;
}

/// OSC 52 selection target.
pub const Selection = enum {
    clipboard,
    primary,

    fn parse(targets: []const u8) Selection {
        for (targets) |target| switch (target) {
            'c' => return .clipboard,
            'p', 's' => return .primary,
            else => {},
        };
        return .clipboard;
    }

    fn char(self: Selection) u8 {
        return switch (self) {
            .clipboard => 'c',
            .primary => 'p',
        };
    }
};

/// Handle OSC 52 selection read/write from the terminal application.
fn handleOsc52(self: *Terminal, rest: []const u8, context: anytype, handle_event: anytype) !void {
    // rest is "<targets>;<base64data|?>"
    const second_semi = std.mem.indexOfScalar(u8, rest, ';') orelse return;
    const selection: Selection = .parse(rest[0..second_semi]);
    const data = rest[second_semi + 1 ..];
    if (std.mem.eql(u8, data, "?")) {
        self.osc52_reads += 1;
        try handle_event(context, .{ .osc_paste_request = selection });
    } else {
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data) catch return;
        self.osc52_buf.clearRetainingCapacity();
        self.osc52_buf.ensureTotalCapacity(self.allocator, decoded_len) catch return;
        self.osc52_buf.items.len = decoded_len;
        std.base64.standard.Decoder.decode(self.osc52_buf.items, data) catch return;
        try handle_event(context, .{ .osc_copy = .{ .selection = selection, .text = self.osc52_buf.items } });
    }
}

/// Send selection text back to the terminal application in response to OSC 52 paste request.
pub fn respondOsc52Paste(self: *Terminal, selection: Selection, text: []const u8) void {
    const encoder = std.base64.standard.Encoder;
    const encoded_len = encoder.calcSize(text.len);
    const encoded_buf = self.allocator.alloc(u8, encoded_len) catch return;
    defer self.allocator.free(encoded_buf);
    const encoded = encoder.encode(encoded_buf, text);
    self.get_pty_writer().print("\x1B]52;{c};{s}\x1B\\", .{ selection.char(), encoded }) catch {};
    self.endOsc52Read();
}

/// End pending OSC 52 read and release held replies.
pub fn endOsc52Read(self: *Terminal) void {
    const pty_writer = self.get_pty_writer();
    defer pty_writer.flush() catch {};
    if (self.osc52_reads == 0) return;
    self.osc52_reads -= 1;
    if (self.osc52_reads > 0) return;
    pty_writer.writeAll(self.held_replies.written()) catch {};
    self.held_replies.clearRetainingCapacity();
}

/// Translate a DEC Special Character and Line Drawing Set codepoint (0x60–0x7E)
/// to its UTF-8 Unicode equivalent. Characters outside that range are returned
/// as a single-byte ASCII string unchanged.
fn decSpecialChar(c: u8) []const u8 {
    return switch (c) {
        '`' => "◆", // 0x60 diamond
        'a' => "▒", // 0x61 checker board
        'b' => "\t", // 0x62 HT (pass through)
        'c' => "\x0c", // 0x63 FF (pass through)
        'd' => "\r", // 0x64 CR (pass through)
        'e' => "\x0a", // 0x65 LF (pass through)
        'f' => "°", // 0x66 degree symbol
        'g' => "±", // 0x67 plus/minus
        'h' => "\n", // 0x68 NL (pass through)
        'i' => "\x0b", // 0x69 VT (pass through)
        'j' => "┘", // 0x6a lower-right corner
        'k' => "┐", // 0x6b upper-right corner
        'l' => "┌", // 0x6c upper-left corner
        'm' => "└", // 0x6d lower-left corner
        'n' => "┼", // 0x6e crossing lines
        'o' => "⎺", // 0x6f upper horizontal line
        'p' => "⎻", // 0x70 middle horizontal line (upper)
        'q' => "─", // 0x71 horizontal line (middle)
        'r' => "⎼", // 0x72 middle horizontal line (lower)
        's' => "⎽", // 0x73 lower horizontal line
        't' => "├", // 0x74 left tee
        'u' => "┤", // 0x75 right tee
        'v' => "┴", // 0x76 bottom tee
        'w' => "┬", // 0x77 top tee
        'x' => "│", // 0x78 vertical line
        'y' => "≤", // 0x79 less than or equal
        'z' => "≥", // 0x7a greater than or equal
        '{' => "π", // 0x7b pi
        '|' => "≠", // 0x7c not equal
        '}' => "£", // 0x7d pound sterling
        '~' => "·", // 0x7e middle dot
        else => &[_]u8{c},
    };
}

const TestTerminal = struct {
    term: Terminal,
    parser: Parser,
    env: std.process.Environ.Map,
    write_buf: [256]u8,

    fn init(self: *TestTerminal, rows: u16) !void {
        const alloc = std.testing.allocator;
        self.env = .init(alloc);
        self.parser = .{ .buf = .init(alloc) };
        self.term = try Terminal.init(std.testing.io, alloc, &.{"true"}, &self.env, .{
            .winsize = .{ .rows = rows, .cols = 10, .x_pixel = 0, .y_pixel = 0 },
        }, &self.write_buf);
        self.term.back_screen = &self.term.back_screen_pri;
        self.term.attachSelection();
    }

    fn deinit(self: *TestTerminal) void {
        self.term.deinit();
        self.parser.buf.deinit();
        self.env.deinit();
    }

    fn feed(self: *TestTerminal, data: []const u8) !void {
        _ = try self.term.processOutput(&self.parser, data, @ptrCast(&self.term), ignoreTerminalEvent, false);
    }

    fn invalidates(self: *TestTerminal, watch: RowRange, data: []const u8) !bool {
        _ = self.term.watchSelection(watch);
        const gen = self.term.selectionGen();
        try self.feed(data);
        return self.term.selectionGen() != gen;
    }
};

test "erase operations invalidate only a selection they overlap" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    const row2: RowRange = .{ .first = 2, .last = 2 };
    const cases = [_]struct { []const u8, bool }{
        .{ "\x1b[1;1H\x1b[K", false },
        .{ "\x1b[3;5H\x1b[K", true },
        .{ "\x1b[3;5H\x1b[1K", true },
        .{ "\x1b[3;5H\x1b[2K", true },
        .{ "\x1b[2;1H\x1b[X", false },
        .{ "\x1b[3;1H\x1b[X", true },
        .{ "\x1b[3;1H\x1b[@", true },
        .{ "\x1b[3;1H\x1b[P", true },
        .{ "\x1b[4;1H\x1b[J", false },
        .{ "\x1b[3;1H\x1b[J", true },
        .{ "\x1b[2;1H\x1b[J", true },
        .{ "\x1b[2;1H\x1b[1J", false },
        .{ "\x1b[3;1H\x1b[1J", true },
        .{ "\x1b[2;1H\x1b[L", true },
        .{ "\x1b[4;1H\x1b[L", false },
        .{ "\x1b[2;1H\x1b[M", true },
        .{ "\x1b[4;1H\x1b[M", false },
        .{ "\x1b[1;2r\x1b[1;1H\x1b[L\x1b[r", false },
        .{ "\x1b[2J", true },
    };
    for (cases) |case| {
        const seq, const expected = case;
        std.testing.expectEqual(expected, try t.invalidates(row2, seq)) catch |e| {
            std.debug.print("sequence: {f}\n", .{std.ascii.hexEscape(seq, .lower)});
            return e;
        };
    }
}

test "an invalidated selection stops watching" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    try std.testing.expect(try t.invalidates(.{ .first = 0, .last = 4 }, "\x1b[K"));
    try std.testing.expectEqual(null, t.term.selection.range);
}

test "erases on the screen do not invalidate a selection in the history" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    try t.feed("1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8");
    try std.testing.expect(!try t.invalidates(.{ .first = 1, .last = 1 }, "\x1b[1;1H\x1b[J"));
    try std.testing.expect(try t.invalidates(.{ .first = 3, .last = 3 }, "\x1b[1;1H\x1b[K"));
}

test "RIS invalidates the selection" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    const gen = t.term.selectionGen();
    try t.feed("\x1bc");
    try std.testing.expect(t.term.selectionGen() != gen);
}

test "region scrolls move a selection inside the region" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    const Case = struct { []const u8, RowRange, ?RowRange };
    const cases = [_]Case{
        .{ "\x1b[2;4r\x1b[S", .{ .first = 2, .last = 2 }, .{ .first = 1, .last = 1 } },
        .{ "\x1b[2;4r\x1b[T", .{ .first = 2, .last = 2 }, .{ .first = 3, .last = 3 } },
        .{ "\x1b[2;4r\x1b[4;1H\n", .{ .first = 2, .last = 3 }, .{ .first = 1, .last = 2 } },
        .{ "\x1b[2;4r\x1b[2;1H\x1bM", .{ .first = 1, .last = 2 }, .{ .first = 2, .last = 3 } },
        .{ "\x1b[2;4r\x1b[S", .{ .first = 1, .last = 1 }, null },
        .{ "\x1b[2;4r\x1b[2S", .{ .first = 2, .last = 2 }, null },
        .{ "\x1b[2;4r\x1b[T", .{ .first = 3, .last = 3 }, null },
        .{ "\x1b[2;4r\x1b[S", .{ .first = 0, .last = 1 }, null },
        .{ "\x1b[2;4r\x1b[S", .{ .first = 3, .last = 4 }, null },
        .{ "\x1b[2;4r\x1b[S", .{ .first = 4, .last = 4 }, .{ .first = 4, .last = 4 } },
        .{ "\x1b[2;4r\x1b[S", .{ .first = 0, .last = 0 }, .{ .first = 0, .last = 0 } },
        .{ "\x1b[S", .{ .first = 2, .last = 4 }, .{ .first = 1, .last = 3 } },
        .{ "\x1b[2;4r\x1b[2;1H\x1b[M", .{ .first = 2, .last = 2 }, .{ .first = 1, .last = 1 } },
        .{ "\x1b[2;4r\x1b[2;1H\x1b[L", .{ .first = 2, .last = 2 }, .{ .first = 3, .last = 3 } },
        .{ "\x1b[1;1H\x1b[2M", .{ .first = 3, .last = 4 }, .{ .first = 1, .last = 2 } },
        .{ "\x1b[2;4r\x1b[2;1H\x1b[M", .{ .first = 1, .last = 1 }, null },
        .{ "\x1b[2;4r\x1b[3;1H\x1b[M", .{ .first = 2, .last = 2 }, null },
        .{ "\x1b[2;4r\x1b[3;1H\x1b[M", .{ .first = 1, .last = 1 }, .{ .first = 1, .last = 1 } },
    };
    for (cases) |case| {
        const seq, const watch, const expected = case;
        errdefer std.debug.print("sequence: {f}\n", .{std.ascii.hexEscape(seq, .lower)});
        const before = t.term.watchSelection(watch);
        try t.feed(seq);
        try t.feed("\x1b[r");
        try std.testing.expectEqual(expected, t.term.selection.range);
        try std.testing.expectEqual(expected == null, t.term.selectionGen() != before.gen);
        const moved: isize = if (expected) |e| @as(isize, @intCast(e.first)) - @as(isize, @intCast(watch.first)) else 0;
        try std.testing.expectEqual(moved, t.term.selectionShift() - before.shift);
    }
}

test "a full screen scroll on the alt screen keeps the selection rows" {
    var t: TestTerminal = undefined;
    try t.init(5);
    defer t.deinit();
    try t.feed("\x1b[?1049h");
    const before = t.term.watchSelection(.{ .first = 2, .last = 2 });
    const dropped = t.term.droppedRows();
    try t.feed("\x1b[5;1H\n");
    try std.testing.expectEqual(dropped + 1, t.term.droppedRows());
    try std.testing.expectEqual(RowRange{ .first = 2, .last = 2 }, t.term.selection.range);
    try std.testing.expectEqual(before.gen, t.term.selectionGen());
}

test "resize keeps the selection only for height changes on the primary screen" {
    const Case = struct { setup: []const u8, rows: u16, cols: u16, watch: RowRange, kept: bool };
    const cases = [_]Case{
        .{ .setup = "", .rows = 8, .cols = 10, .watch = .{ .first = 2, .last = 2 }, .kept = true },
        .{ .setup = "1\r\n2\r\n3\r\n4\r\n5", .rows = 3, .cols = 10, .watch = .{ .first = 2, .last = 2 }, .kept = true },
        .{ .setup = "\x1b[H", .rows = 3, .cols = 10, .watch = .{ .first = 1, .last = 1 }, .kept = true },
        .{ .setup = "\x1b[H", .rows = 3, .cols = 10, .watch = .{ .first = 3, .last = 3 }, .kept = false },
        .{ .setup = "", .rows = 5, .cols = 12, .watch = .{ .first = 2, .last = 2 }, .kept = false },
        .{ .setup = "\x1b[?1049h", .rows = 8, .cols = 10, .watch = .{ .first = 2, .last = 2 }, .kept = false },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var t: TestTerminal = undefined;
        try t.init(5);
        defer t.deinit();
        try t.feed(case.setup);
        const before = t.term.watchSelection(case.watch);
        try t.term.resize(.{ .rows = case.rows, .cols = case.cols, .x_pixel = 0, .y_pixel = 0 }, false);
        try std.testing.expectEqual(case.kept, t.term.selectionGen() == before.gen);
        if (case.kept) try std.testing.expectEqual(case.watch, t.term.selection.range.?);
    }
}

test "prompt marks after a clear survive a reflowing resize" {
    var t: TestTerminal = undefined;
    try t.init(6);
    defer t.deinit();
    const cmd = "\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\ls\r\n\x1b]133;C\x1b\\out\r\n\x1b]133;D;0\x1b\\";
    try t.feed(cmd ++ cmd);
    try t.feed("\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\clear\r\n\x1b]133;C\x1b\\\x1b[H\x1b[2J");
    try t.feed("\x1b]133;D;0\x1b\\\x1b]133;A\x1b\\$ \x1b]133;B\x1b\\");
    try std.testing.expectEqual(Screen.ShellState{ .at_prompt_with_input = .{ .last_exit_code = 0 } }, t.term.shellState());
    try t.term.resize(.{ .rows = 6, .cols = 8, .x_pixel = 0, .y_pixel = 0 }, true);
    try std.testing.expectEqual(Screen.ShellState{ .at_prompt_with_input = .{ .last_exit_code = 0 } }, t.term.shellState());
    const prompt = t.term.back_screen_pri.currentPrompt().?;
    try std.testing.expectEqual(@as(u16, 2), prompt.input.?.col);
}
