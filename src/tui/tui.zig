const std = @import("std");
const build_options = @import("build_options");
const tp = @import("thespian");
const cbor = @import("cbor");
const log = @import("log");
const project_manager = @import("project_manager");
const file_watcher = @import("file_watcher");
const root = @import("soft_root").root;
const vcs_repo = @import("vcs_repo.zig");
const conpty_downloader = @import("conpty_download.zig");
const tracy = @import("tracy");
const builtin = @import("builtin");
const file_link = @import("file_link");
const shell = @import("shell");
const Buffer = @import("Buffer");

pub const renderer = @import("renderer");
const crash = @import("crash");
const stdio_capture = @import("stdio_capture.zig");
const DelayedMessageQueue = @import("DelayedMessageQueue.zig");
const FileProbe = @import("FileProbe.zig");
const input = @import("input");
const MouseEvent = @import("MouseEvent");
const command = @import("command");
const SessionContext = @import("SessionContext");
const EventHandler = @import("EventHandler");
const keybind = @import("keybind");
const syntax = @import("syntax");

pub const Clipboard = @import("Clipboard.zig");
const Widget = @import("Widget.zig");
const MessageFilter = @import("MessageFilter.zig");
const MainView = @import("mainview.zig");
const logview = @import("logview.zig");
pub const Menu = @import("Menu.zig");
pub const MiniEditor = @import("MiniEditor.zig");
pub const MenuPopup = @import("mode/overlay/MenuPopup.zig");
pub const PasteEvent = @import("PasteEvent.zig");
const MenuButton = @import("MenuButton.zig");
const IdleAction = @import("config").IdleAction;
const DbusClient = @import("DbusClient.zig");
const RcServer = @import("RcServer");
const Terminal = @import("Terminal");

pub const server_icon = "󰒋";

// exports for unittesting
pub const exports = struct {
    pub const mode = struct {
        pub const helix = @import("mode/helix.zig");
        pub const vcs_hunks = @import("mode/overlay/vcs_hunks.zig");
    };
    pub const editor = @import("editor.zig");
    pub const jump_labels = @import("jump_labels.zig");
    pub const MiniBuffer = @import("MiniBuffer.zig");
    pub const ScrollAnimation = @import("ScrollAnimation.zig");
    pub const info_box_placement = @import("info_box_placement.zig");
    pub const info_history = @import("info_history.zig");
    pub const link_dispatch = @import("link_dispatch.zig");
    pub const CompletionProviders = @import("CompletionProviders.zig");
};

const Allocator = std.mem.Allocator;

allocator: Allocator,
rdr_: renderer,
render_pid: ?tp.pid = null,
top_layer_: ?*renderer.Layer = null,
top_layer_handle: ?renderer.Layer.Handle = null,
top_layer_id_: ?renderer.Layer.Id = null,
stdio_capture_stdout: ?tp.pid = null,
stdio_capture_stderr: ?tp.pid = null,
stdio_capture_cleanup: ?crash.CleanupHandle = null,
config_: @import("config"),
config_bufs: ?*std.heap.ArenaAllocator,
session_tab_width: ?usize = null,
editorconfig_values: std.StringHashMapUnmanaged(cbor.Raw) = .empty,
editorconfig_trust_: EditorConfigTrust,
highlight_columns_: []const u16,
highlight_columns_configured: []const u16,
frame_time: usize, // in microseconds
frame_clock: tp.metronome,
frame_clock_running: bool = false,
frame_last_time: i64 = 0,
file_probe: FileProbe,
render_blocks: std.AutoHashMapUnmanaged(usize, tp.timeout) = .empty,
next_render_block: usize = 1,
render_skipped: bool = false,
receiver: Receiver,
mainview_: ?Widget = null,
on_ui_ready: DelayedMessageQueue,
on_init: DelayedMessageQueue,
message_filters_: MessageFilter.List,
input_mode_: ?Mode = null,
delayed_init_done: bool = false,
delayed_init_input_mode: ?Mode = null,
input_mode_outer_: ?Mode = null,
input_listeners_: EventHandler.List,
keyboard_focus: ?Widget = null,
keyboard_focus_outer: ?Widget = null,
mini_mode_: ?MiniMode = null,
hover_focus: ?Widget = null,
terminal_focus: bool = true,
last_hover: ?MouseEvent.Coord = null,
commands: Commands = undefined,
logger: log.Logger,
drag_source: ?Widget = null,
drag_button: MouseEvent.Button = .none,
drag_press: ?struct { coord: MouseEvent.Coord, button: MouseEvent.Button } = null,
hover_capture: ?MouseEvent.Button = null,
scroll: MouseEvent.Scroll.Accumulator = .init,
dark_theme: Widget.Theme,
light_theme: Widget.Theme,
idle_frame_count: usize = 0,
unrendered_input_events_count: usize = 0,
init_timer: ?tp.timeout,
sigwinch_signal: ?tp.signal = null,
no_sleep: bool = false,
final_exit: []const u8 = "normal",
render_pending: bool = false,
keepalive_timer: ?tp.Cancellable = null,
input_idle_timer: ?tp.Cancellable = null,
mouse_idle_timer: ?tp.Cancellable = null,
render_deadline_timer: ?tp.Cancellable = null,
fontface_: []const u8 = "",
fontfaces_: std.ArrayList([]const u8) = .empty,
input_is_idle: bool = false,
messages_handled: usize = 0,
enable_input_idle_timer: bool = true,
enable_mouse_idle_timer: bool = false,
query_cache_: *syntax.QueryCache,
frames_rendered_: usize = 0,
clipboard_: Clipboard,
session: *SessionContext,
paste_requests: std.ArrayList(PasteRequest) = .empty,
log_followers: std.ArrayList(command.Reply) = .empty,
trace_followers: std.ArrayList(TraceFollower) = .empty,
expired_paste_requests: std.ArrayList(PasteRequest) = .empty,
next_paste_request_id: u64 = 1,
color_scheme: Widget.Theme.Type = .dark,
color_scheme_locked: bool = false,
hint_mode: HintMode = .none,
last_palette: ?LastPalette = null,
vcs_terminal_request: ?VcsTerminalRequest = null,
idle_actions_: std.ArrayList(IdleAction) = .empty,

auto_run_timer: ?tp.Cancellable = null,

rc_server: ?RcServer = null,

dbus_client: if (build_options.gui and builtin.os.tag != .windows and builtin.os.tag != .macos)
    ?DbusClient
else
    void,

const HintMode = enum { none, all, mode, global };

fn context_keyhints_filter(self: *const Self) @import("keyhints.zig").Filter {
    if (self.mini_mode_ != null)
        return if (self.config_.enable_minimode_keyhints) .mode else .prefix;
    if (self.input_mode_outer_ != null)
        return if (self.config_.enable_overlay_keyhints and !self.is_generic_overlay_mode()) .mode else .prefix;
    if (focused_panel_mode() != null)
        return if (self.config_.enable_panel_keyhints) .mode else .prefix;
    return .prefix;
}

const generic_overlay_modes = [_][]const u8{
    "overlay/palette",
    "overlay/dropdown",
    "overlay/dropdown-noninvasive",
    "overlay/confirm",
    "overlay/menu",
};

fn is_generic_overlay_mode(self: *const Self) bool {
    const mode = self.input_mode_ orelse return false;
    for (generic_overlay_modes) |name| if (std.mem.eql(u8, mode.mode, name)) return true;
    return false;
}

fn toggle_keyhints_option(self: *Self, comptime option: []const u8, name: []const u8) !void {
    @field(self.config_, option) = !@field(self.config_, option);
    self.logger.print("{s} key hints {s}", .{ name, if (@field(self.config_, option)) "enabled" else "disabled" });
    try save_config();
}

fn set_hint_mode(self: *Self, hint_mode: HintMode) HintMode {
    const previous = self.hint_mode;
    self.hint_mode = hint_mode;
    @import("keyhints.zig").reset_scroll();
    return previous;
}

pub fn keyhints_input_mode() ?*const Mode {
    return current().hints_input_mode();
}

fn hints_input_mode(self: *const Self) ?*const Mode {
    if (self.mini_mode_ == null and self.input_mode_outer_ == null)
        if (focused_panel_mode()) |mode| return mode;
    return if (self.input_mode_) |*mode| mode else null;
}

fn focused_panel_mode() ?*const Mode {
    return (mainview() orelse return null).focused_panel_mode();
}

const LastPalette = struct {
    type_: PaletteType,
    ctx: command.Context,
};

const VcsTerminalRequest = struct {
    action: vcs_repo.TerminalAction,
    path: []const u8,
};

pub const PaletteType = enum {
    open_recent,
    vcs_status,
};

pub const PasteRequester = union(enum) {
    focus,
    vt: struct { id: u64, selection: Terminal.Selection },
};

const PasteRequest = struct {
    id: u64,
    source_type: PasteEvent.SourceType,
    requester: PasteRequester,
    replied: bool = false,
};

const max_paste_requests = 16;

const keepalive = std.time.us_per_day * 365; // one year
const idle_frames = 2;
const mouse_idle_time_milliseconds = 3000;

const init_delay = 1; // ms

const Self = @This();

const Receiver = tp.Receiver(*Self);
const Commands = command.Collection(cmds);

const StartArgs = struct { allocator: Allocator };

pub fn spawn(allocator: Allocator, ctx: *tp.context, eh: anytype, env: ?tp.env) !tp.pid {
    return try ctx.spawn_link(StartArgs{ .allocator = allocator }, start, "tui", eh, env);
}

pub fn spawn_session(allocator: Allocator, env: tp.env) !tp.pid {
    return try tp.spawn_link_env(allocator, StartArgs{ .allocator = allocator }, start, "tui", env);
}

fn start(args: StartArgs) tp.result {
    command.context_check = &context_check;
    _ = tp.set_trap(true);
    var self = init(args.allocator) catch |e| return tp.exit_error(e, @errorReturnTrace());
    errdefer self.deinit();
    tp.receive(&self.receiver);
}

const headless = std.mem.eql(u8, renderer.renderer_name, "headless");

const InitError = error{
    OutOfMemory,
    ThespianContextCreateFailed,
    ThespianMetronomeInitFailed,
    ThespianMetronomeStartFailed,
    ThespianSignalInitFailed,
    ThespianSpawnFailed,
    ThespianTimeoutInitFailed,
    UnknownTheme,
} || renderer.Error ||
    root.ConfigDirError ||
    root.ConfigWriteError ||
    keybind.LoadError ||
    DbusClient.Error;

fn init(allocator: Allocator) InitError!*Self {
    const session = try SessionContext.create(allocator);
    const previous_session = SessionContext.enter(session);
    defer _ = SessionContext.enter(previous_session);

    if (!tp.env.get().is("log-stdout"))
        log.stdout(.disable);

    var conf, const conf_bufs = root.read_config(@import("config"), allocator);

    if (conf.start_debugger_on_crash) @import("crash").set_jit_debugger(true);

    Widget.retain_themes();
    errdefer Widget.release_themes(allocator);
    const dark_theme = Widget.get_theme_by_name(allocator, conf.theme) orelse Widget.get_theme_by_name(allocator, "dark_modern") orelse return error.UnknownTheme;
    conf.theme = dark_theme.name;
    const light_theme = Widget.get_theme_by_name(allocator, conf.light_theme) orelse Widget.get_theme_by_name(allocator, "default-light") orelse return error.UnknownTheme;
    conf.light_theme = light_theme.name;

    const frame_rate: usize = @intCast(tp.env.get().num("frame-rate"));
    if (frame_rate != 0)
        conf.frame_rate = frame_rate;
    const effective_frame_rate = effective_frame_rate_for(conf.frame_rate);
    tp.env.get().num_set("frame-rate", @intCast(effective_frame_rate));
    const frame_time = std.time.us_per_s / effective_frame_rate;
    const frame_clock = try tp.metronome.init(frame_time);

    tp.env.get().set("lsp_verbose", conf.lsp_output == .verbose);
    tp.env.get().set("follow_directory_symlinks", conf.follow_directory_symlinks);
    tp.env.get().set("enable_file_watcher", conf.enable_file_watcher);
    tp.env.get().set("enable_vcs_watcher", conf.enable_vcs_watcher);
    tp.env.get().set("log_ignored_links", conf.log_ignored_links);
    tp.env.get().num_set("maximum_symlink_depth", @intCast(conf.maximum_symlink_depth));
    tp.env.get().proc_set("tui", tp.self_pid());

    var self = try allocator.create(Self);
    // don't destroy
    // if tui fails it is catastrophic anyway and we don't want to cause nock-on errors
    // errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .editorconfig_trust_ = .init(allocator),
        .config_ = conf,
        .config_bufs = conf_bufs,
        .highlight_columns_ = if (conf.highlight_columns_enabled) conf.highlight_columns else &.{},
        .highlight_columns_configured = conf.highlight_columns,
        .rdr_ = try renderer.init(allocator, self, tp.env.get().is("no-alternate"), conf.enable_terminal_cursor, dispatch_initialized),
        .frame_time = frame_time,
        .frame_clock = frame_clock,
        .frame_clock_running = true,
        .receiver = .init(receive, dtor, self),
        .on_ui_ready = DelayedMessageQueue.init(allocator),
        .on_init = DelayedMessageQueue.init(allocator),
        .file_probe = .init(allocator),
        .message_filters_ = MessageFilter.List.init(allocator),
        .input_listeners_ = EventHandler.List.init(allocator),
        .logger = log.logger("tui"),
        .init_timer = if (build_options.gui) null else try tp.timeout.init_ms(init_delay, tp.message.fmt(
            .{"init"},
        )),
        .no_sleep = tp.env.get().is("no-sleep"),
        .query_cache_ = try syntax.QueryCache.create(root.get_io(), allocator, .{ .lock = true }),
        .dark_theme = dark_theme,
        .light_theme = light_theme,
        .dbus_client = if (@TypeOf(self.dbus_client) != void)
            DbusClient.init(self.allocator) catch |e| blk: {
                std.log.info("dbus init failed: {t}", .{e});
                break :blk null;
            },
        .clipboard_ = .init(allocator),
        .session = session,
    };
    session.state(Instance).self = self;

    logview.init(allocator);
    log.subscribe() catch |e| self.logger.err("log subscribe", e);

    if (@hasDecl(renderer, "spawn"))
        self.render_pid = try renderer.spawn(root.get_io(), root.get_init().gpa);

    if (tp.env.get().is("log-input"))
        self.input_listeners_.add(EventHandler.bind(self, listen_input_log)) catch {};

    self.rdr_.set_sgr_pixel_mode_support(self.config_.enable_sgr_pixel_mode_support);
    self.rdr_.handler_ctx = self;
    self.rdr_.dispatch_input = dispatch_input;
    self.rdr_.dispatch_mouse = dispatch_mouse;
    self.rdr_.dispatch_mouse_drag = dispatch_mouse_drag;
    self.rdr_.dispatch_event = dispatch_event;
    try self.rdr_.run(if (self.render_pid) |*p| p.ref() else null);

    if (!tp.env.get().is("log-stdout") and !headless) {
        log.stderr(.disable);
        self.install_stdio_capture();
    }

    try project_manager.start();

    try frame_clock.start();
    try self.commands.init(self);
    try keybind.init(self.config_.keybind_mode);
    keybind.set_filter_options(.{ .os = self.config_.keybind_os, .ui = if (build_options.gui)
        self.config_.keybind_ui_gui
    else
        self.config_.keybind_ui_tui });
    @import("Vt.zig").register_profile_keybindings();
    errdefer self.deinit();
    switch (builtin.os.tag) {
        .windows => {
            self.keepalive_timer = try tp.self_pid().delay_send_cancellable(allocator, "tui.keepalive", keepalive, .{"keepalive"});
        },
        else => if (!headless) try self.listen_sigwinch(),
    }
    self.mainview_ = try MainView.create(allocator);
    resize();
    save_config() catch |e| self.logger.err("save_config", e);
    try self.init_input_namespace();
    if (tp.env.get().str("restore-session-file").len > 0) {
        command.executeName("restore_session", .empty()) catch |e| self.logger.err("restore_session", e);
    }
    self.start_config_watcher();
    const rc_socket = tp.env.get().str("rc-socket");
    if (rc_socket.len > 0)
        self.rc_server = try RcServer.create(allocator, rc_socket);
    return self;
}

fn init_input_namespace(self: *Self) InitError!void {
    var mode_parts = std.mem.splitScalar(u8, self.config_.input_mode, '/');
    const namespace_name = mode_parts.first();
    keybind.set_namespace(namespace_name) catch {
        self.logger.print_err("keybind", "unknown mode {s}", .{namespace_name});
        try keybind.set_namespace("flow");
        self.config_.input_mode = "flow";
        save_config() catch |e| self.logger.err("save_config", e);
    };
    self.show_keybind_load_failures();
}

fn show_keybind_load_failures(self: *Self) void {
    const failures = keybind.load_failures();
    if (failures.len == 0) return;
    defer keybind.clear_load_failures();
    for (failures) |failure|
        self.logger.print_err("keybind", "{s}:{d}:{d}: {t}", .{ std.fs.path.basename(failure.file_path), failure.location.line, failure.location.column, failure.err });
    const mv = mainview() orelse return;
    mv.show_keybind_load_failures(failures) catch |e| self.logger.err("keybind", e);
}

fn init_delayed(self: *Self, ctx: command.Context) command.Result {
    self.delayed_init_done = true;
    defer self.on_init.set(.xon) catch {};
    if (self.input_mode_) |_| {
        if (self.delayed_init_input_mode) |delayed_init_input_mode| {
            if (self.input_mode_outer_ == null) {
                self.input_mode_outer_ = delayed_init_input_mode;
                self.delayed_init_input_mode = null;
            }
        }
    } else {
        if (self.delayed_init_input_mode) |delayed_init_input_mode| {
            try enter_input_mode(self, delayed_init_input_mode, ctx);
            self.delayed_init_input_mode = null;
        } else {
            try cmds.enter_mode(self, .fmt(.{keybind.default_mode}));
        }
    }
    self.start_auto_run_timer();
}

fn dtor(self: *Self) void {
    self.allocator.destroy(self);
}

fn install_stdio_capture(self: *Self) void {
    if (builtin.os.tag == .windows) return;
    self.stdio_capture_stdout = stdio_capture.start(self.allocator, .stdout) catch |e| ret: {
        std.log.err("stdio capture (stdout) failed: {}", .{e});
        break :ret null;
    };
    self.stdio_capture_stderr = stdio_capture.start(self.allocator, .stderr) catch |e| ret: {
        std.log.err("stdio capture (stderr) failed: {}", .{e});
        break :ret null;
    };
    if (self.stdio_capture_stdout != null or self.stdio_capture_stderr != null)
        self.stdio_capture_cleanup = crash.add_cleanup(.{ .ctx = self, .func = stdio_capture_crash_cleanup });
}

fn stdio_capture_crash_cleanup(_: *anyopaque) void {
    stdio_capture.restore_all();
}

fn deinit_stdio_capture(self: *Self) void {
    if (self.stdio_capture_cleanup) |h| {
        crash.remove_cleanup(h);
        self.stdio_capture_cleanup = null;
    }
    if (self.stdio_capture_stdout) |*p| {
        p.send(.{"term"}) catch {};
        p.deinit();
        self.stdio_capture_stdout = null;
    }
    if (self.stdio_capture_stderr) |*p| {
        p.send(.{"term"}) catch {};
        p.deinit();
        self.stdio_capture_stderr = null;
    }
}

fn deinit(self: *Self) void {
    log.unsubscribe() catch {};
    if (self.rc_server) |*rcs| rcs.shutdown();
    if (@TypeOf(self.dbus_client) != void) if (self.dbus_client) |*dbc| {
        dbc.deinit();
        self.dbus_client = null;
    };
    self.on_ui_ready.deinit();
    self.on_init.deinit();
    self.file_probe.deinit();
    self.deinit_stdio_capture();
    if (self.auto_run_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.auto_run_timer = null;
    }
    if (self.input_idle_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.input_idle_timer = null;
    }
    if (self.mouse_idle_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.mouse_idle_timer = null;
    }
    if (self.keepalive_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.keepalive_timer = null;
    }
    if (self.render_deadline_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.render_deadline_timer = null;
    }
    if (self.input_mode_) |*m| {
        m.deinit();
        self.input_mode_ = null;
    }
    if (self.delayed_init_input_mode) |*m| {
        m.deinit();
        self.delayed_init_input_mode = null;
    }
    self.idle_actions_.deinit(self.allocator);
    self.commands.deinit();
    if (self.mainview_) |*mv| mv.deinit(self.allocator);
    self.clear_editorconfig_values();
    self.editorconfig_values.deinit(self.allocator);
    self.editorconfig_trust_.deinit();
    var render_blocks = self.render_blocks.valueIterator();
    while (render_blocks.next()) |t| {
        t.cancel() catch {};
        t.deinit();
    }
    self.render_blocks.deinit(self.allocator);
    self.message_filters_.deinit();
    self.input_listeners_.deinit();
    if (self.frame_clock_running)
        self.frame_clock.stop() catch {};
    if (self.sigwinch_signal) |sig| sig.deinit();
    self.frame_clock.deinit();
    self.rdr_.stop();
    self.rdr_.deinit();
    if (self.render_pid) |*p| p.deinit();
    self.logger.deinit();
    self.query_cache_.deinit();
    root.free_config(self.allocator, self.config_bufs);
    self.clipboard_.deinit();
    self.paste_requests.deinit(self.allocator);
    self.log_followers.deinit(self.allocator);
    self.trace_followers.deinit(self.allocator);
    self.expired_paste_requests.deinit(self.allocator);
    if (builtin.mode == .debug) {
        Widget.release_themes(self.allocator);
        if (self.input_mode_outer_) |*m| {
            m.deinit_command = null;
            m.deinit();
            self.input_mode_outer_ = null;
        }
        if (self.last_palette) |palette| {
            self.allocator.free(palette.ctx.args.buf);
            self.last_palette = null;
        }
        if (self.vcs_terminal_request) |request| {
            self.allocator.free(request.path);
            self.vcs_terminal_request = null;
        }
    }
    self.session.destroy();
}

fn listen_input_log(_: *Self, _: tp.pid_ref, m: tp.message) tp.result {
    var buf: [512]u8 = undefined;
    const json = m.to_json(&buf) catch |e| return tp.exit_error(e, @errorReturnTrace());
    std.log.info("input: {s}", .{json});
}

fn listen_sigwinch(self: *Self) error{ThespianSignalInitFailed}!void {
    if (self.sigwinch_signal) |old| old.deinit();
    self.sigwinch_signal = try tp.signal.init(@backingInt(std.posix.SIG.WINCH), tp.message.fmt(.{"sigwinch"}));
}

fn handle_input_idle(self: *Self) void {
    self.input_is_idle = true;
    var buf: [32]u8 = undefined;
    const m = tp.message.fmtbuf(&buf, .{"input_idle"}) catch return;
    _ = self.send_widgets(tp.self_pid(), m) catch return;
    self.run_commands("idle", self.config_.idle_commands);
}

fn run_commands(self: *Self, context: []const u8, commands: ?[]const []const u8) void {
    for (commands orelse return) |cmd|
        command.executeName(cmd, .empty()) catch |e| self.logger.print_err(context, "{s} command '{s}' failed: {t}", .{ context, cmd, e });
}

fn update_input_idle_timer(self: *Self) void {
    if (!self.enable_input_idle_timer) return;
    if (self.input_is_idle) blk: {
        self.input_is_idle = false;
        var buf: [32]u8 = undefined;
        const m = tp.message.fmtbuf(&buf, .{"input_active"}) catch break :blk;
        _ = self.send_widgets(tp.self_pid(), m) catch {};
    }

    const delay = std.time.us_per_ms * @as(u64, self.config_.input_idle_time_ms);
    if (self.input_idle_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.input_idle_timer = null;
    }
    self.input_idle_timer = tp.self_pid().delay_send_cancellable(self.allocator, "tui.input_idle_timer", delay, .{"INPUT_IDLE"}) catch return;
}

pub fn reset_input_idle_timer() void {
    const self = current();
    self.update_input_idle_timer();
}

fn update_mouse_idle_timer(self: *Self) void {
    if (!self.enable_mouse_idle_timer) return;
    const delay = std.time.us_per_ms * @as(u64, mouse_idle_time_milliseconds);
    if (self.mouse_idle_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.mouse_idle_timer = null;
    }
    self.mouse_idle_timer = tp.self_pid().delay_send_cancellable(self.allocator, "tui.mouse_idle_timer", delay, .{"MOUSE_IDLE"}) catch return;
}

fn auto_run(self: *Self, ctx: command.Context) void {
    const auto_run_cmds = self.config_.auto_run_commands orelse return;
    for (auto_run_cmds) |cmd|
        command.executeName(cmd, ctx) catch |e| self.logger.print_err("autorun", "auto run command '{s}' failed: {t}", .{ cmd, e });
    self.start_auto_run_timer();
}

fn start_auto_run_timer(self: *Self) void {
    const delay = std.time.us_per_s * @as(u64, self.config_.auto_run_time_seconds);
    if (self.auto_run_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.auto_run_timer = null;
    }
    self.auto_run_timer = tp.self_pid().delay_send_cancellable(self.allocator, "tui.auto_run_timer", delay, .{"AUTO_RUN"}) catch return;
}

fn receive(self: *Self, from: tp.pid_ref, m: tp.message) tp.result {
    const frame = tracy.initZone(@src(), .{ .name = "tui" });
    defer frame.deinit();
    const previous_session = SessionContext.enter(self.session);
    defer _ = SessionContext.enter(previous_session);
    errdefer {
        var err: tp.ScopedError = .{};
        tp.store_error(&err);
        defer tp.restore_error(&err);
        self.deinit();
    }
    if (!try m.match(.{ "sync", tp.more })) self.messages_handled +%= 1;

    self.receive_safe(from, m) catch |e| {
        if (std.mem.eql(u8, "normal", tp.error_text()))
            return error.Exit;
        if (std.mem.eql(u8, "restart", tp.error_text()))
            return error.Exit;
        self.logger.err("UI", tp.exit_error(e, @errorReturnTrace()));
    };
}

fn send_command_result(self: *Self, cmd: []const u8, reply: command.Reply, result: tp.result, async_response: bool) void {
    need_render(@src());
    if (result) |_| {
        if (async_response) return;
        _ = reply.send("ok");
    } else |e| {
        const msg: tp.message = if (e == error.Exit) .{ .buf = tp.error_message() } else tp.exit_message(e, null);
        _ = reply.send(.{ "error", cbor.Raw{ .bytes = msg.buf } });
        self.logger.err(cmd, e);
    }
}

fn receive_safe(self: *Self, from: tp.pid_ref, m: tp.message) !void {
    if (try m.match(.{ "RDR", tp.more })) {
        self.rdr_.process_renderer_event(m.buf) catch |e| switch (e) {
            error.UnexpectedRendererEvent => return tp.unexpected(m),
            else => return e,
        };
        try self.dispatch_flush_input_event();
        if (self.unrendered_input_events_count > 0 and !self.frame_clock_running)
            need_render(@src());
        return;
    }

    if (try m.match(.{"flush_input"})) {
        try self.dispatch_flush_input_event();
        need_render(@src());
        return;
    }

    if (try m.match(.{ "VT", tp.more }))
        return @import("Vt.zig").Manager.receive_event(from, m) catch |e| self.logger.err("vt", e);

    if (try m.match(.{ "debug_tap_id", tp.more }))
        return self.send_to_trace_followers(m);

    if (try m.match(.{ "log", tp.more })) {
        // no error logging to avoid a log loop
        const known = logview.entries().len;
        logview.process_log(m) catch {};
        self.send_to_log_followers(logview.entries()[known..]);
        _ = self.message_filters_.filter(from, m) catch {};
        return;
    }

    if (self.message_filters_.filter(from, m) catch |e| return self.logger.err("filter", e))
        return;

    var cmd: []const u8 = undefined;
    var cmd_id: command.ID = undefined;
    var ctx: cmds.Ctx = .empty();
    if (try m.match(.{ "cmd", tp.extract(&cmd) }))
        return command.executeName(cmd, ctx) catch |e| self.logger.err(cmd, e);
    if (try m.match(.{ "cmd", tp.extract(&cmd_id) }))
        return command.execute(cmd_id, command.get_name(cmd_id) orelse "(unknown)", ctx) catch |e| self.logger.err("command", e);

    var arg: []const u8 = undefined;
    var reply: command.Reply = undefined;

    if (try m.match(.{ "cmd", tp.extract(&cmd), tp.extract_cbor(&arg) })) {
        ctx.args = .{ .buf = arg };
        return command.executeName(cmd, ctx) catch |e| self.logger.err(cmd, e);
    }
    if (try m.match(.{ "cmd", tp.extract(&cmd_id), tp.extract_cbor(&arg) })) {
        ctx.args = .{ .buf = arg };
        return command.execute(cmd_id, command.get_name(cmd_id) orelse "(unknown)", ctx) catch |e| self.logger.err("command", e);
    }
    if (!self.delayed_init_done and try m.match(.{ "cmd", tp.any, tp.any, .{ "reply", tp.more } }))
        return self.on_init.post_raw(m);
    var sync_count: usize = 0;
    if (try m.match(.{ "sync", tp.extract(&sync_count), tp.extract(&reply.piid), tp.extract(&reply.id) })) {
        if (sync_count == self.messages_handled) {
            _ = reply.send("ok");
            return;
        }
        return tp.self_pid().send(.{ "sync", self.messages_handled, reply.piid, reply.id });
    }
    var async_response = false;
    if (try m.match(.{ "cmd", tp.extract(&cmd), tp.extract_cbor(&arg), .{ "reply", tp.extract(&reply.piid), tp.extract(&reply.id) } })) {
        ctx.args = .{ .buf = arg };
        ctx.reply = reply;
        ctx.async_response = &async_response;
        return self.send_command_result(cmd, reply, command.executeName(cmd, ctx), async_response);
    }
    if (try m.match(.{ "cmd", tp.extract(&cmd_id), tp.extract_cbor(&arg), .{ "reply", tp.extract(&reply.piid), tp.extract(&reply.id) } })) {
        ctx.args = .{ .buf = arg };
        ctx.reply = reply;
        ctx.async_response = &async_response;
        const name = command.get_name(cmd_id) orelse "(unknown)";
        return self.send_command_result(name, reply, command.execute(cmd_id, name, ctx), async_response);
    }

    if (try m.match(.{ "dbus", tp.more }))
        return if (@TypeOf(self.dbus_client) != void) if (self.dbus_client) |*dbc|
            dbc.receive(from, m);

    if (try m.match(.{"quit"})) {
        config_watcher.shutdown();
        project_manager.shutdown();
        return;
    }
    if (try m.match(.{ "project_manager", "shutdown" })) {
        project_manager.shutdown_restarted(from);
        return tp.exit(self.final_exit);
    }

    if (try m.match(.{"restart"})) {
        if (mainview()) |mv| mv.write_restart_session() catch {};
        config_watcher.shutdown();
        project_manager.shutdown();
        self.final_exit = "restart";
        return;
    }

    if (builtin.os.tag != .windows)
        if (try m.match(.{"sigwinch"})) {
            try self.listen_sigwinch();
            self.rdr_.sigwinch() catch |e| return self.logger.err("query_resize", e);
            return;
        };

    if (try m.match(.{"resize"})) {
        const old_box = screen();
        resize();
        const box = screen();
        if (box.w != old_box.w and box.h != old_box.h)
            message("{d}x{d}", .{ box.w, box.h });
        return;
    }

    if (try PasteEvent.match(m)) |event| {
        try self.dispatch_flush_input_event();
        return self.dispatch_paste(event);
    }

    if (try m.match(.{ "paste_reply", tp.more }))
        return self.handle_paste_reply(m);

    if (try m.match(.{ "conpty_download", tp.more }))
        return conpty_downloader.receive(m);

    if (try m.match(.{ "paste_reply_end", tp.more }))
        return self.handle_paste_reply_end(m);

    if (try m.match(.{"render"})) {
        self.render_pending = false;
        if (!self.frame_clock_running)
            self.render();
        return;
    }

    var render_block: usize = 0;
    var render_block_name: []const u8 = undefined;
    if (try m.match(.{ "render_block_timeout", tp.extract(&render_block), tp.extract(&render_block_name) })) {
        if (self.render_blocks.contains(render_block)) {
            self.logger.print_err("render", "render block {d} ({s}) timed out", .{ render_block, render_block_name });
            unblock_render(@fromBackingInt(@intCast(render_block)));
        }
        return;
    }
    if (try m.match(.{ "render_block_expired", tp.extract(&render_block), tp.extract(&render_block_name) })) {
        unblock_render(@fromBackingInt(@intCast(render_block)));
        return;
    }

    var new_frame_rate: usize = 0;
    if (try m.match(.{ "render", "frame_rate", tp.extract(&new_frame_rate) })) {
        if (new_frame_rate == 0 or new_frame_rate == self.config_.frame_rate)
            return;
        self.config_.frame_rate = new_frame_rate;
        const effective_frame_rate = effective_frame_rate_for(new_frame_rate);
        self.frame_time = std.time.us_per_s / effective_frame_rate;
        @import("VtManager.zig").set_frame_time(self.frame_time);
        tp.env.get().num_set("frame-rate", @intCast(effective_frame_rate));
        self.frame_clock.stop() catch {};
        self.frame_clock.deinit();
        self.frame_clock = try tp.metronome.init(self.frame_time);
        if (self.frame_clock_running)
            try self.frame_clock.start();
        return;
    }

    var counter: usize = undefined;
    if (try m.match(.{ "tick", tp.extract(&counter) })) {
        self.render();
        return;
    }

    if (try m.match(.{"init"})) {
        try self.init_delayed(ctx);
        self.render();
        if (self.init_timer) |*timer| {
            timer.deinit();
            self.init_timer = null;
        } else if (!build_options.gui) {
            return tp.unexpected(m);
        }
        return;
    }

    if (try m.match(.{"mouse_leave"}))
        return;

    if (try m.match(.{ "K", tp.more }))
        return;

    if (try m.match(.{ "N", tp.more }))
        return;

    if (try self.send_widgets(from, m))
        return;

    if (try m.match(.{"focus_in"})) {
        self.terminal_focus = true;
        std.log.debug("focus_in", .{});
        need_render(@src());
        return;
    }

    if (try m.match(.{"focus_out"})) {
        self.terminal_focus = false;
        std.log.debug("focus_out", .{});
        self.clear_hover_focus(@src()) catch {};
        self.last_hover = null;
        need_render(@src());
        return;
    }

    if (try m.match(.{ "exit", tp.more })) if (get_buffer_manager()) |buffer_manager| if (buffer_manager.is_file_store(from)) {
        buffer_manager.file_store_exited();
        if (!try m.match(.{ "exit", "normal" })) {
            self.logger.print_err("file_store", "file store exited: {f}", .{m});
            project_manager.request_file_store() catch |e| self.logger.err("file_store", e);
        }
        return;
    };

    if (try m.match(.{ "exit", tp.more })) if (mainview()) |mv| if (try mv.actor_exited(from.instance_id(), ctx))
        return;

    if (try m.match(.{ "exit", tp.more })) {
        if (try m.match(.{ tp.string, "normal" }) or
            try m.match(.{ tp.string, "timeout_error", 125, "Operation aborted." }) or //linux
            try m.match(.{ tp.string, "timeout_error", 995, tp.more }) or // windows -> "The I/O operation has been aborted because of either a thread exit or an application request."
            try m.match(.{ tp.string, "timeout_error", 89, "Operation aborted." }) or //macos
            try m.match(.{ tp.string, "timeout_error", 85, "Operation aborted." }) or //freebsd
            try m.match(.{ tp.string, "DEADSEND", tp.more }) or
            try m.match(.{ tp.string, "error.LspFailed", tp.more }) or
            try m.match(.{ tp.string, "error.NoLsp", tp.more }))
            return;
    }

    var msg: []const u8 = undefined;
    if (try m.match(.{ "exit", tp.extract(&msg) }) or try m.match(.{ "exit", tp.extract(&msg), tp.more })) {
        self.logger.err_msg("tui", msg);
        return;
    }

    if (try m.match(.{ "PRJ", "recent_projects", tp.more })) // async recent projects request
        return self.enter_overlay_mode_with_args(@import("mode/overlay/open_recent_project.zig").Type, .{ .io = ctx.io, .now = ctx.now, .args = m });

    if (try m.match(.{ "PRJ", "vcs_id", tp.more }))
        return if (mainview()) |mv| mv.vcs_id_update(m);

    var out_of_sync_path: []const u8 = undefined;
    if (try m.match(.{ "PRJ", "lsp_out_of_sync", tp.extract(&out_of_sync_path) })) {
        if (get_buffer_manager()) |buffer_manager| if (buffer_manager.get_buffer_for_file(out_of_sync_path)) |buffer|
            @import("buffer_lsp.zig").reopen(buffer);
        return;
    }

    if (try m.match(.{ "PRJ", "vcs_file_state", tp.more }))
        return if (mainview()) |mv| mv.receive_vcs_file_state(m);

    if (try m.match(.{ "vcs_status", tp.more }))
        return if (mainview()) |mv| mv.vcs_status_update(m);

    if (try m.match(.{ "PRJ", "vcs_content", tp.more }))
        return if (mainview()) |mv| mv.vcs_content_update(m);

    if (try m.match(.{ "PRJ", "git_blame", tp.more })) {
        return if (mainview()) |mv| mv.vcs_blame_update(m);
    }

    if (try m.match(.{ "PRJ", "triggerCharacters", tp.more }))
        return if (mainview()) |mv| mv.trigger_characters_update(m);

    if (try m.match(.{ "PRJ", "completionResolveProvider", tp.more }))
        return if (mainview()) |mv| mv.completion_resolve_provider_update(m);

    if (try m.match(.{ "PRJ", "lsp_restarted", tp.more }))
        return if (mainview()) |mv| mv.lsp_restarted(m);

    if (try m.match(.{ "PRJ", "vcs_repo", tp.more }))
        return self.vcs_terminal_repo(m);

    if (try m.match(.{ "PRJ", tp.more })) // drop late project manager query responses
        return;

    if (try m.match(.{ "DIFF", tp.more })) // drop late diff responses
        return;

    if (@import("syntax_worker.zig").drop_result(m)) // destroy late syntax worker results
        return;

    if (try m.match(.{"INPUT_IDLE"})) {
        if (self.input_idle_timer) |*t| t.deinit();
        self.input_idle_timer = null;
        self.handle_input_idle();
        return;
    }

    if (try m.match(.{"MOUSE_IDLE"})) {
        if (self.mouse_idle_timer) |*t| t.deinit();
        self.mouse_idle_timer = null;
        try self.clear_hover_focus(@src());
        return;
    }

    if (try m.match(.{"AUTO_RUN"})) {
        if (self.auto_run_timer) |*t| t.deinit();
        self.auto_run_timer = null;
        self.auto_run(ctx);
        return;
    }

    if (try m.match(.{ "fontface", "done" })) {
        return self.enter_overlay_mode(@import("mode/overlay/fontface_palette.zig").Type, ctx);
    }

    var fontface_: []const u8 = undefined;
    if (try m.match(.{ "fontface", "current", tp.extract(&fontface_) })) {
        if (self.fontface_.len > 0) self.allocator.free(self.fontface_);
        self.fontface_ = "";
        self.fontface_ = try self.allocator.dupe(u8, fontface_);
        return;
    }

    if (try m.match(.{ "fontface", tp.extract(&fontface_) })) {
        try self.fontfaces_.append(self.allocator, try self.allocator.dupe(u8, fontface_));
        return;
    }

    if (try m.match(.{ "color_scheme", "dark" })) {
        self.logger.print("system color scheme event: dark", .{});
        self.set_color_scheme_(.dark);
        return;
    }

    if (try m.match(.{ "color_scheme", "light" })) {
        self.logger.print("system color scheme event: light", .{});
        self.set_color_scheme_(.light);
        return;
    }

    if (try m.match(.{"capability_detection_complete"})) {
        if (!self.rdr_.vx.caps.color_scheme_updates)
            self.set_terminal_style(self.current_theme());
        return self.on_ui_ready.set(.xon);
    }

    if (try m.match(.{ "filter", "term", "exited", tp.more })) // drop late filter errors
        return;

    if (try m.match(.{ "line_number_mode", tp.more })) // drop broadcast messages
        return;

    if (try m.match(.{ "line_number_style", tp.more })) // drop broadcast messages
        return;

    if (try m.match(.{ "inline_vcs_diff", tp.more })) // drop broadcast messages
        return;

    if (try m.match(.{ "MINI", tp.more })) // drop late mini mode replies
        return;

    if (try m.match(.{ "HOVER", tp.more })) // drop late hover events
        return;

    if (try m.match(.{ "buffer_manager", "reap" })) {
        if (get_buffer_manager()) |buffer_manager| buffer_manager.reap();
        return;
    }

    if (try m.match(.{ "FS", tp.more })) { // file store events
        if (self.file_probe.receive(root.get_io(), m)) {
            need_render(@src());
            return;
        }
        if (mainview()) |mv| if (try mv.receive_file_operation(m))
            return;
        self.invalidate_probe(m);
        if (get_buffer_manager()) |buffer_manager| {
            switch (buffer_manager.receive_file_store_message(from, m)) {
                .modified => need_render(@src()),
                .reloaded, .changed_on_disk => {
                    need_render(@src());
                    self.run_commands("on disk change", self.config_.on_disk_change_commands);
                },
                .nochange => {},
            }
            if (try m.match(.{ "FS", "ready" }))
                self.file_probe.start_queued(buffer_manager);
        }
        return;
    }

    if (try m.match(.{ "FW", "change", tp.more })) // project file watcher events
        return;

    if (try m.match(.{ "FW", "rename", tp.more })) // project file watcher events
        return;

    var changed_path: []const u8 = undefined;
    if (try m.match(.{ "CFG", "change", tp.extract(&changed_path), tp.more })) {
        self.config_file_changed(changed_path);
        return;
    }

    var editorconfig_map: cbor.Raw = undefined;
    if (try m.match(.{ "EC", "update", tp.extract(&changed_path), tp.extract(&editorconfig_map) })) {
        self.editorconfig_update(changed_path, editorconfig_map);
        return;
    }

    var renamed_to: []const u8 = undefined;
    if (try m.match(.{ "CFG", "rename", tp.extract(&changed_path), tp.extract(&renamed_to), tp.more })) {
        self.config_file_changed(changed_path);
        self.config_file_changed(renamed_to);
        return;
    }

    if (try m.match(.{ "completion_pending", tp.more }))
        return;

    return tp.unexpected(m);
}

fn render(self: *Self) void {
    if (self.render_blocks.count() > 0) {
        self.render_skipped = true;
        if (self.frame_clock_running) {
            self.frame_clock.stop() catch {};
            self.frame_clock_running = false;
        }
        return;
    }
    defer self.frames_rendered_ += 1;
    const current_time = root.get_now().toMicroseconds();
    if (current_time < self.frame_last_time) { // clock moved backwards
        self.frame_last_time = current_time;
        return;
    }
    const time_delta = current_time - self.frame_last_time;
    if (!(time_delta >= self.frame_time * 2 / 3)) {
        if (self.frame_clock_running)
            return;
    }
    self.frame_last_time = current_time;

    {
        const frame = tracy.initZone(@src(), .{ .name = "tui update" });
        defer frame.deinit();
        if (self.mainview_) |mv| mv.update();
    }

    const more = ret: {
        const frame = tracy.initZone(@src(), .{ .name = "tui render" });
        defer frame.deinit();
        self.rdr_.stdplane().erase();
        const theme_ = self.current_theme();
        const continue_mainview = if (self.mainview_) |mv| mv.render(theme_) else false;

        const keyhints = @import("keyhints.zig");
        const filter: keyhints.Filter = switch (self.hint_mode) {
            .none => self.context_keyhints_filter(),
            .all => .all,
            .mode => .mode,
            .global => .global,
        };
        keyhints.render_input_mode(self.hints_input_mode(), self.allocator, filter, self.config_.keyhints_details, self.config_.enable_prefix_keyhints, .all, theme_);

        break :ret continue_mainview;
    };

    if (self.render_deadline_timer) |*t| {
        t.cancel() catch {};
        t.deinit();
        self.render_deadline_timer = null;
    }

    const render_deadline: ?i64 = ret: {
        const frame = tracy.initZone(@src(), .{ .name = renderer.log_name ++ " render" });
        defer frame.deinit();
        const dl = self.rdr_.render(self.terminal_focus) catch |e| blk: {
            self.logger.err("render", e);
            break :blk @as(?i64, null);
        };
        tracy.frameMark();
        self.unrendered_input_events_count = 0;
        break :ret dl;
    };

    self.top_layer_reset();

    self.idle_frame_count = if (self.unrendered_input_events_count > 0)
        0
    else
        self.idle_frame_count + 1;

    const deadline_within_frame = if (render_deadline) |dl|
        dl - root.get_now().toMicroseconds() < @as(i64, @intCast(self.frame_time))
    else
        false;

    if (more or deadline_within_frame or self.idle_frame_count < idle_frames or self.no_sleep) {
        if (!self.frame_clock_running) {
            self.frame_clock.start() catch {};
            self.frame_clock_running = true;
            tp.trace(tp.channel.widget, .{ "frame_clock_running", "started", more });
        }
    } else {
        if (render_deadline) |deadline| {
            const delay_us: u64 = @intCast(@max(0, deadline - root.get_now().toMicroseconds()));
            self.render_deadline_timer = tp.self_pid().delay_send_cancellable(
                self.allocator,
                "tui.render_deadline",
                delay_us,
                .{"render"},
            ) catch null;
        }

        if (self.frame_clock_running) {
            self.frame_clock.stop() catch {};
            self.frame_clock_running = false;
            tp.trace(tp.channel.widget, .{ "frame_clock_running", "stopped", more });
        }
    }
}

fn active_event_handler(self: *Self) ?EventHandler {
    const mode = self.input_mode_ orelse return null;
    return mode.event_handler orelse mode.input_handler;
}

fn dispatch_flush_input_event(self: *Self) error{ Exit, NoSpaceLeft }!void {
    var buf: [32]u8 = undefined;
    const mode = self.input_mode_ orelse return;
    if (mode.input_handler) |ih| try ih.send(tp.self_pid(), try tp.message.fmtbuf(&buf, .{"F"}));
    if (mode.event_handler) |eh| try eh.send(tp.self_pid(), try tp.message.fmtbuf(&buf, .{"F"}));
}

fn dispatch_initialized(ctx: *anyopaque) void {
    _ = ctx;
    tp.self_pid().send(.{"init"}) catch |e| switch (e) {
        error.Exit => {}, // safe to ignore
    };
}

fn dispatch_input(ctx: *anyopaque, cbor_msg: []const u8) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.update_input_idle_timer();
    const m: tp.message = .{ .buf = cbor_msg };
    const from = tp.self_pid();
    self.unrendered_input_events_count += 1;
    self.input_listeners_.send(from, m) catch {};
    if (self.keyboard_focus) |w|
        if (w.send(from, m) catch |e| ret: {
            self.logger.err("focus", e);
            break :ret false;
        })
            return;
    if (self.input_mode_) |mode| if (mode.input_handler) |ih|
        ih.send(from, m) catch |e| self.logger.err("input handler", e);
}

/// copying is required so nested commands do not stomp on the event
fn copy_input_event(buf: []u8, args: tp.message) error{InputEventTooLarge}!tp.message {
    if (args.buf.len > buf.len) return error.InputEventTooLarge;
    @memcpy(buf[0..args.buf.len], args.buf);
    return .{ .buf = buf[0..args.buf.len] };
}

fn dispatch_mouse(ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    const m: tp.message = .{ .buf = cbor_msg };
    var scroll: MouseEvent.Scroll.Input = undefined;
    if (m.match(.{ "scroll_input", tp.extract(&scroll) }) catch false)
        return self.dispatch_scroll(scroll);
    self.update_mouse_idle_timer();
    const from = tp.self_pid();
    if (!(m.match(.{ MouseEvent.Type.motion, tp.more }) catch false))
        self.unrendered_input_events_count += 1;
    self.input_listeners_.send(from, m) catch {};
    const send_func = if (self.drag_source) |_| &send_mouse_drag else &send_mouse;
    send_func(self, coord, from, m) catch |e| self.logger.err("dispatch mouse", e);
    var btn: MouseEvent.Button = .none;
    _ = m.match(.{ tp.any, tp.extract(&btn), tp.more }) catch false;
    if (m.match(.{ MouseEvent.Type.press, tp.more }) catch false) {
        if (is_drag_button(btn))
            self.drag_press = .{ .coord = coord, .button = btn };
    } else if (self.drag_press) |press| if (press.button == btn) {
        self.drag_press = null;
    };
    self.maybe_reset_drag_source(btn);
    if (self.hover_capture == btn and (m.match(.{ MouseEvent.Type.release, tp.more }) catch false)) {
        self.hover_capture = null;
        _ = self.update_hover(coord) catch {};
    }
}

fn dispatch_scroll(self: *Self, scroll: MouseEvent.Scroll.Input) void {
    const pixels_per_step: f32 = @floatFromInt(self.config_.scroll_pixels_per_step);
    const amt = self.scroll.scroll(scroll.unit, scroll.delta, pixels_per_step, self.config_.scroll_delta_multiplier);
    if (scroll.mods.ctrl and scroll.mods.alt and scroll.delta.y != 0) {
        if (comptime @hasDecl(renderer, "set_lineheight"))
            if (amt.step.y != 0) command.executeName("adjust_lineheight", .fmt(.{-10 * amt.step.y})) catch {};
        return;
    }
    if (scroll.mods.ctrl and scroll.delta.y != 0) {
        if (comptime @hasDecl(renderer, "adjust_fontsize"))
            if (amt.step.y != 0) self.rdr_.adjust_fontsize(@floatFromInt(-amt.step.y));
        return;
    }
    if (amt.step.x == 0 and amt.step.y == 0 and amt.delta.x == 0 and amt.delta.y == 0 and scroll.phase != .stop)
        return;
    const event: MouseEvent.Scroll = .{
        .coord = scroll.coord,
        .mods = scroll.mods,
        .source = scroll.source,
        .phase = scroll.phase,
        .axis = scroll.axis,
        .amount = amt,
    };
    var buf: [128]u8 = undefined;
    const msg = tp.message.fmtbuf(&buf, .{ "scroll", event }) catch return;
    dispatch_mouse(self, event.coord, msg.buf);
}

fn is_drag_button(btn: MouseEvent.Button) bool {
    return switch (btn) {
        .left, .middle, .right, .button_8, .button_9, .button_10, .button_11 => true,
        else => false,
    };
}

fn dispatch_mouse_drag(ctx: *anyopaque, coord: MouseEvent.Coord, cbor_msg: []const u8) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.update_mouse_idle_timer();
    const m: tp.message = .{ .buf = cbor_msg };
    const from = tp.self_pid();
    self.unrendered_input_events_count += 1;
    self.input_listeners_.send(from, m) catch {};
    var btn: MouseEvent.Button = .none;
    if (!(m.match(.{ tp.any, tp.extract(&btn), tp.more }) catch false))
        return;
    if (self.drag_press) |press| if (press.button == btn) {
        if (self.drag_source == null) {
            if (press.coord.x >= 0 and press.coord.y >= 0)
                self.set_drag_source(self.find_coord_widget(press.coord), btn);
        }
        self.send_mouse_drag(coord, from, m) catch |e| self.logger.err("dispatch mouse", e);
        return;
    };

    if (self.drag_source != null and self.drag_button == btn)
        self.set_drag_source(null, .none);
    _ = self.update_hover(coord) catch {};
}

fn dispatch_event(ctx: *anyopaque, cbor_msg: []const u8) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    const m: tp.message = .{ .buf = cbor_msg };
    self.unrendered_input_events_count += 1;
    self.dispatch_flush_input_event() catch |e| self.logger.err("dispatch event flush", e);
    tp.self_pid().send_raw(m) catch |e| self.logger.err("dispatch event", e);
}

const paste_log = std.log.scoped(.paste);

pub fn request_paste(source_type: PasteEvent.SourceType, requester: PasteRequester) void {
    const self = current();
    const request: PasteRequest = .{
        .id = self.next_paste_request_id,
        .source_type = if (source_type == .primary_selection and primary_is_clipboard()) .clipboard else source_type,
        .requester = requester,
    };
    self.next_paste_request_id += 1;

    if (builtin.os.tag == .windows and @hasDecl(renderer, "request_windows_clipboard") and request.source_type == .clipboard) {
        const text = renderer.request_windows_clipboard(self.allocator) catch |e| {
            end_paste(request);
            return self.logger.err("clipboard", e);
        };
        defer self.allocator.free(text);
        if (text.len == 0) return end_paste(request);
        return self.deliver_paste(request, .{ .source = .pull, .source_type = request.source_type, .content = text }) catch |e|
            self.logger.err("paste", e);
    }

    if (self.paste_requests.items.len >= max_paste_requests) {
        const dropped = self.paste_requests.orderedRemove(0);
        paste_log.debug("request {d} dropped, queue full", .{dropped.id});
        if (!dropped.replied) end_paste(dropped);
    }
    self.paste_requests.append(self.allocator, request) catch |e| {
        end_paste(request);
        return self.logger.err("paste", e);
    };
    switch (request.source_type) {
        .clipboard => self.rdr_.request_system_clipboard(),
        .primary_selection => self.rdr_.request_primary_selection(),
    }
}

fn oldest_paste_request(list: []PasteRequest, source_type: PasteEvent.SourceType, unreplied: bool) ?usize {
    for (list, 0..) |request, i|
        if (request.source_type == source_type and !(unreplied and request.replied)) return i;
    return null;
}

fn handle_paste_reply(self: *Self, m: tp.message) !void {
    var source_type: PasteEvent.SourceType = undefined;
    if (!try m.match(.{ "paste_reply", tp.extract(&source_type), tp.more })) return;
    var text: []const u8 = &.{};
    _ = try m.match(.{ "paste_reply", tp.any, tp.extract(&text) });

    const idx = oldest_paste_request(self.paste_requests.items, source_type, true) orelse {
        if (oldest_paste_request(self.expired_paste_requests.items, source_type, false)) |i| {
            const expired = self.expired_paste_requests.orderedRemove(i);
            switch (expired.requester) {
                .focus => if (text.len > 0) {
                    // some hosts (ghostty) answer DA1 before the clipboard read
                    // for .focus requests the target is chosen on arrival anyway, so we just take the best bet
                    paste_log.debug("late reply to expired request {d} delivered", .{expired.id});
                    try self.dispatch_flush_input_event();
                    return self.dispatch_paste(.{ .source = .pull, .source_type = source_type, .content = text });
                },
                .vt => paste_log.debug("late reply to expired request {d} ignored", .{expired.id}),
            }
        } else paste_log.debug("reply dropped, no pending request", .{});
        return;
    };
    self.paste_requests.items[idx].replied = true;
    const request = self.paste_requests.items[idx];
    if (text.len == 0) {
        paste_log.debug("request {d} denied or empty", .{request.id});
        return end_paste(request);
    }
    try self.dispatch_flush_input_event();
    return self.deliver_paste(request, .{ .source = .pull, .source_type = request.source_type, .content = text });
}

fn handle_paste_reply_end(self: *Self, m: tp.message) !void {
    var source_type: PasteEvent.SourceType = undefined;
    if (!try m.match(.{ "paste_reply_end", tp.extract(&source_type) })) return;
    const idx = oldest_paste_request(self.paste_requests.items, source_type, false) orelse {
        paste_log.debug("end dropped, no pending request", .{});
        return;
    };
    const request = self.paste_requests.orderedRemove(idx);
    if (request.replied) return;
    paste_log.debug("request {d} got no reply", .{request.id});
    end_paste(request);
    if (self.expired_paste_requests.items.len >= max_paste_requests)
        _ = self.expired_paste_requests.orderedRemove(0);
    try self.expired_paste_requests.append(self.allocator, request);
}

fn end_paste(request: PasteRequest) void {
    switch (request.requester) {
        .focus => {},
        .vt => |vt| @import("Vt.zig").Manager.end_osc52_read(vt.id),
    }
}

fn deliver_paste(self: *Self, request: PasteRequest, event: PasteEvent) !void {
    switch (request.requester) {
        .focus => return self.dispatch_paste(event),
        .vt => |vt| @import("Vt.zig").Manager.respond_osc52_paste(vt.id, vt.selection, event.content),
    }
}

fn dispatch_paste(self: *Self, event: PasteEvent) !void {
    if (self.keyboard_focus) |w| {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        try event.write(&buf.writer);
        if (!try w.send(tp.self_pid(), .{ .buf = buf.written() }))
            paste_log.debug("dropped, focused widget does not accept paste", .{});
        return;
    }
    if (self.input_mode_outer_ != null) {
        const id = command.get_id("mini_mode_paste") orelse {
            paste_log.debug("dropped, mode {s} does not accept paste", .{if (self.input_mode_) |mode| mode.mode else "(none)"});
            return;
        };
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        try cbor.writeValue(&buf.writer, .{event.content});
        return command.execute(id, "mini_mode_paste", .init(.{ .buf = buf.written() }));
    }
    return paste_to_editor(event.content);
}

pub const PasteOptions = struct { source_type: PasteEvent.SourceType = .clipboard };

/// generate a queued paste event
pub fn paste(text: []const u8, opts: PasteOptions) error{Exit}!void {
    const event: PasteEvent = .{ .source = .internal, .source_type = opts.source_type, .content = text };
    return event.send(tp.self_pid());
}

pub fn paste_to_editor(text: []const u8) !void {
    const self = current();
    if (command.get_id("paste") == null) {
        paste_log.debug("dropped, no editor", .{});
        return;
    }
    {
        const text_ = try self.clipboard_.system_clipboard_text(self.allocator);
        defer self.allocator.free(text_);
        if (std.mem.eql(u8, text_, text))
            return command.executeName("paste", command.fmt(.{0}));
    }
    return command.executeName("paste", command.fmt(.{text}));
}

fn find_coord_widget(self: *Self, coord: MouseEvent.Coord) ?Widget {
    const Ctx = struct {
        coord: MouseEvent.Coord,
        best: ?Widget = null,
        best_rank: i32 = std.math.minInt(i32),
        fn find(ctx_: *anyopaque, w: Widget, evt: Widget.WalkEvent) bool {
            if (evt == .begin) return false;
            const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
            if (!w.is_coord_inside(ctx.coord)) return false;
            const rank = w.z_rank();
            if (ctx.best == null or rank > ctx.best_rank) {
                ctx.best = w;
                ctx.best_rank = rank;
            }
            return false; // never stop: visit every containing widget
        }
    };
    var ctx: Ctx = .{ .coord = coord };
    if (self.mainview_) |*mv| _ = mv.walk(&ctx, Ctx.find);
    return ctx.best;
}

fn is_live_widget_ptr(self: *Self, w_: Widget) bool {
    const Ctx = struct {
        w: Widget,
        fn find(ctx_: *anyopaque, w: Widget, _: Widget.WalkEvent) bool {
            const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
            return ctx.w.ptr == w.ptr;
        }
    };
    var ctx: Ctx = .{ .w = w_ };
    return if (self.mainview_) |*mv| mv.walk(&ctx, Ctx.find) else false;
}

pub fn dump_widget_tree(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const self = current();
    const Ctx = struct {
        writer: *std.Io.Writer,
        indent: usize = 0,
        allocator: std.mem.Allocator,
        layers: std.ArrayList(*const renderer.Layer) = .empty,
        fn dump(ctx_: *anyopaque, w: Widget, evt: Widget.WalkEvent) bool {
            const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
            switch (evt) {
                .begin => {
                    ctx.write_indent();
                    ctx.write_widget(w);
                    ctx.writer.writeAll(" {\n") catch {};
                    ctx.indent += 2;
                },
                .visit => {
                    ctx.write_indent();
                    ctx.write_widget(w);
                    ctx.writer.writeAll("\n") catch {};
                },
                .end => {
                    ctx.indent -|= 2;
                    ctx.write_indent();
                    ctx.writer.writeAll("}\n") catch {};
                },
            }
            return false;
        }
        fn write_indent(ctx: *@This()) void {
            for (0..ctx.indent) |_| _ = ctx.writer.write(" ") catch 0;
        }
        fn write_widget(ctx: *@This(), w: Widget) void {
            var name_buf: [w.plane.name_buf.len]u8 = undefined;
            const name = w.name(&name_buf);
            ctx.writer.print("{s}: {s} on 0x{X} at {d}x{d}+{d}+{d}", .{
                name,
                w.vtable.type_name,
                if (w.plane.layer) |l| @intFromPtr(l) else 0,
                w.plane.dim_x(),
                w.plane.dim_y(),
                w.plane.abs_x(),
                w.plane.abs_y(),
            }) catch {};
            if (w.plane.layer) |l| ctx.add_layer(l);
        }
        fn add_layer(ctx: *@This(), l: *const renderer.Layer) void {
            for (ctx.layers.items) |e| if (e == l) return;
            ctx.layers.append(ctx.allocator, l) catch {};
        }
    };
    var ctx: Ctx = .{ .writer = writer, .allocator = self.allocator };
    defer ctx.layers.deinit(self.allocator);
    if (self.mainview_) |*mv| _ = mv.walk(&ctx, Ctx.dump);

    std.mem.sort(*const renderer.Layer, ctx.layers.items, {}, struct {
        fn lt(_: void, a: *const renderer.Layer, b: *const renderer.Layer) bool {
            return @backingInt(a.z_index) < @backingInt(b.z_index);
        }
    }.lt);

    const fmt = "  0x{X}\tid:{d}\tz:{d}\torigin_px:{d},{d}\tgrid:{d}x{d}\tcell:{d}x{d}\tpx:{d}x{d}\n";

    try writer.writeAll("\nlayers (composite order, low z first):\n");
    {
        const s = self.stdplane().window.screen;
        const cw = self.stdplane().cell_x();
        const ch = self.stdplane().cell_y();
        try writer.writeAll("           ");
        try writer.print(
            fmt,
            .{ @as(usize, 0), 0, 0, 0, 0, s.width, s.height, cw, ch, s.width_pix, s.height_pix },
        );
    }
    for (ctx.layers.items) |l| {
        try writer.print(
            fmt,
            .{
                @intFromPtr(l),
                @backingInt(l.id),
                @backingInt(l.z_index),
                l.origin_px_x,
                l.origin_px_y,
                l.screen.width,
                l.screen.height,
                l.cell_x(),
                l.cell_y(),
                l.screen.width_pix,
                l.screen.height_pix,
            },
        );
    }
}

pub const FocusAction = enum { same, changed, notfound };

pub fn set_focus_by_widget(w: Widget) FocusAction {
    const mv = mainview() orelse return .notfound;
    clear_keyboard_focus();
    return mv.focus_view_by_widget(w);
}

pub fn set_focus_by_mouse_event() FocusAction {
    const self = current();
    const mv = mainview() orelse return .notfound;
    const hover_focus = self.hover_focus orelse return .notfound;
    const keyboard_focus = if (self.keyboard_focus) |prev| prev.ptr else null;
    if (hover_focus.ptr == keyboard_focus) return .same;
    clear_keyboard_focus();
    switch (mv.focus_view_by_widget(hover_focus)) {
        .notfound => {},
        else => |action| return action,
    }
    hover_focus.focus();
    return .changed;
}

pub fn is_keyboard_focused() bool {
    const self = current();
    return self.keyboard_focus != null;
}

pub fn is_keyboard_focus(w: Widget) bool {
    const self = current();
    if (self.keyboard_focus) |f| if (f.ptr == w.ptr) return true;
    return is_deferred_keyboard_focus(w);
}

pub fn set_keyboard_focus(w: Widget) void {
    const self = current();
    if (self.keyboard_focus) |prev| prev.unfocus();
    self.keyboard_focus = w;
}

pub fn release_keyboard_focus(w: Widget) void {
    const self = current();
    if (self.keyboard_focus) |cur| if (cur.ptr == w.ptr) {
        self.keyboard_focus = null;
    };
}

pub fn clear_keyboard_focus() void {
    const self = current();
    if (self.keyboard_focus) |prev| prev.unfocus();
    self.keyboard_focus = null;
}

pub fn is_deferred_keyboard_focus(w: Widget) bool {
    const self = current();
    if (self.input_mode_outer_ == null) return false;
    return if (self.keyboard_focus_outer) |outer| outer.ptr == w.ptr else false;
}

pub fn transfer_keyboard_focus(from: Widget, to: Widget) void {
    const self = current();
    if (self.keyboard_focus) |cur| if (cur.ptr == from.ptr) {
        clear_keyboard_focus();
        to.focus();
        return;
    };
    if (self.input_mode_outer_ == null) return;
    if (self.keyboard_focus_outer) |outer| if (outer.ptr == from.ptr) {
        self.keyboard_focus_outer = to;
    };
}

fn send_widgets(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    const frame = tracy.initZone(@src(), .{ .name = "tui widgets" });
    defer frame.deinit();
    tp.trace(tp.channel.widget, m);
    return if (self.mainview_) |mv|
        mv.send(from, m)
    else
        false;
}

fn send_mouse(self: *Self, coord: MouseEvent.Coord, from: tp.pid_ref, m: tp.message) tp.result {
    tp.trace(tp.channel.input, m);
    if (try self.update_hover(coord)) |w|
        try send_mouse_to(w, from, m);
}

fn send_mouse_drag(self: *Self, coord: MouseEvent.Coord, from: tp.pid_ref, m: tp.message) tp.result {
    tp.trace(tp.channel.input, m);
    _ = try self.update_hover(coord);
    if (self.drag_source) |w| if (self.is_live_widget_ptr(w)) {
        try send_mouse_to(w, from, m);
    };
}

fn send_mouse_to(w: Widget, from: tp.pid_ref, m: tp.message) tp.result {
    if (try w.send(from, m)) return;
    var event: MouseEvent.Scroll = undefined;
    if (try m.match(.{ "scroll", tp.extract(&event) }))
        try send_wheel_presses(w, from, event);
}

fn send_wheel_presses(w: Widget, from: tp.pid_ref, event: MouseEvent.Scroll) tp.result {
    const axes = [_]struct { presses: i32, back: MouseEvent.Button, forward: MouseEvent.Button }{
        .{ .presses = event.amount.step.y, .back = .wheel_up, .forward = .wheel_down },
        .{ .presses = event.amount.step.x, .back = .wheel_right, .forward = .wheel_left },
    };
    var buf: [64]u8 = undefined;
    for (axes) |axis| {
        const button = if (axis.presses < 0) axis.back else axis.forward;
        const press = tp.message.fmtbuf(&buf, .{ MouseEvent.Type.press, button, event.coord, event.mods }) catch return;
        for (0..@abs(axis.presses)) |_| _ = try w.send(from, press);
    }
}

fn update_hover(self: *Self, coord: MouseEvent.Coord) !?Widget {
    self.last_hover = coord;
    @import("keyhints.zig").mouse_moved();
    if (self.hover_capture != null) if (self.hover_focus) |h| if (self.is_live_widget_ptr(h))
        return h;
    if (coord.x >= 0 and coord.y >= 0) if (self.find_coord_widget(coord)) |w| {
        if (if (self.hover_focus) |h| h.ptr != w.ptr else true) {
            tp.trace(tp.channel.debug, .{ "update_hover", if (self.hover_focus) |h| @as(u64, @intFromPtr(h.ptr)) else 0, @as(u64, @intFromPtr(w.ptr)) });
            if (self.hover_focus) |h| if (self.is_live_widget_ptr(h))
                try send_hover_msg(h, false);
            self.hover_focus = w;
            try send_hover_msg(w, true);
            need_render(@src());
        }
        return w;
    };
    try self.clear_hover_focus(@src());
    return null;
}

fn clear_hover_focus(self: *Self, src: std.builtin.SourceLocation) tp.result {
    if (self.hover_focus) |h| if (self.is_live_widget_ptr(h)) {
        try send_hover_msg(h, false);
        need_render(@src());
    };
    tp.trace(tp.channel.debug, .{ "tui", "clear_hover_focus", if (self.hover_focus) |h| @intFromPtr(h.ptr) else 0, src.fn_name, src.file, src.line });
    self.hover_focus = null;
}

fn send_hover_msg(widget: Widget, hover: bool) tp.result {
    var buf: [256]u8 = undefined;
    tp.trace(tp.channel.debug, .{ "hover_msg", @intFromPtr(widget.ptr), hover });
    _ = try widget.send(tp.self_pid(), tp.message.fmtbuf(&buf, .{ "H", hover }) catch |e| return tp.exit_error(e, @errorReturnTrace()));
}

pub fn refresh_hover(src: std.builtin.SourceLocation) void {
    const self = current();
    tp.trace(tp.channel.debug, .{ "tui", "refresh_hover", if (self.hover_focus) |h| @intFromPtr(h.ptr) else 0, src.fn_name, src.file, src.line });
    if (self.last_hover) |coord|
        _ = self.update_hover(coord) catch {}
    else
        self.clear_hover_focus(src) catch {};
}

pub fn reset_hover(src: std.builtin.SourceLocation) void {
    const self = current();
    self.clear_hover_focus(src) catch {};
}

const config_watcher: file_watcher.Instance = .{ .name = "config_watcher", .tag = "CFG" };

fn start_config_watcher(self: *Self) void {
    const config_dir = root.get_config_dir(null) catch |e| return self.logger.err("config_watcher", e);
    config_watcher.watch(config_dir) catch |e| self.logger.err("config_watcher", e);
    self.maybe_watch_desktop_theme_file();
}

fn config_file_changed(self: *Self, path: []const u8) void {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const config_file = root.get_config_file_name(@import("config"), &file_name_buffer) catch return;
    if (std.mem.eql(u8, config_file, path))
        self.reload_config();
    if (comptime @hasDecl(renderer, "reload_config"))
        if (root.get_config_file_name(@import("gui_config"), &file_name_buffer)) |gui_config_file| {
            if (std.mem.eql(u8, gui_config_file, path))
                self.rdr_.reload_config();
        } else |_| {};
    if (self.config_.desktop_theme_file.len > 0 and std.mem.eql(u8, self.config_.desktop_theme_file, path))
        self.read_desktop_theme_file() catch {};
    if (@import("lsp_config").settings_server_name(path, tp.env.get().str("project"))) |lsp_name|
        project_manager.lsp_settings_changed(lsp_name, .if_changed) catch {};
    @import("Vt.zig").profile_config_changed(path);
}

pub fn save_config() (root.ConfigDirError || root.ConfigWriteError)!void {
    const self = current();
    try root.write_config(self.config_, self.allocator);
}

fn editorconfig_update(self: *Self, abs_path: []const u8, map: cbor.Raw) void {
    if (!self.config_.enable_editorconfig) return;
    const owned: cbor.Raw = .{ .bytes = self.allocator.dupe(u8, map.bytes) catch return };
    const gop = self.editorconfig_values.getOrPut(self.allocator, abs_path) catch return self.allocator.free(owned.bytes);
    if (gop.found_existing) {
        self.allocator.free(gop.value_ptr.bytes);
    } else {
        gop.key_ptr.* = self.allocator.dupe(u8, abs_path) catch {
            self.editorconfig_values.removeByPtr(gop.key_ptr);
            return self.allocator.free(owned.bytes);
        };
    }
    gop.value_ptr.* = owned;
    if (mainview()) |mv| mv.editorconfig_update(abs_path, owned);
    need_render(@src());
}

pub const EditorConfigTrust = @import("editorconfig_trust.zig");

pub fn editorconfig_trust() *EditorConfigTrust {
    return &current().editorconfig_trust_;
}

pub fn get_editorconfig_values(abs_path: []const u8) ?cbor.Raw {
    return current().editorconfig_values.get(abs_path);
}

pub fn forget_editorconfig_values(abs_path: []const u8) void {
    const self = current();
    const kv = self.editorconfig_values.fetchRemove(abs_path) orelse return;
    self.allocator.free(kv.key);
    self.allocator.free(kv.value.bytes);
}

fn clear_editorconfig_values(self: *Self) void {
    var i = self.editorconfig_values.iterator();
    while (i.next()) |p| {
        self.allocator.free(p.key_ptr.*);
        self.allocator.free(p.value_ptr.bytes);
    }
    self.editorconfig_values.clearRetainingCapacity();
}

fn enable_editorconfig_changed(self: *Self) void {
    if (self.config_.enable_editorconfig) {
        project_manager.editorconfig_client(.add) catch |e| self.logger.err("editorconfig", e);
    } else {
        project_manager.editorconfig_client(.remove) catch |e| self.logger.err("editorconfig", e);
        self.clear_editorconfig_values();
        if (mainview()) |mv| mv.clear_editorconfig_values();
    }
}

fn reload_config(self: *Self) void {
    const allocator = self.allocator;
    const conf, const conf_bufs = root.read_config(@import("config"), allocator);
    defer root.free_config(self.allocator, conf_bufs);
    const enable_editorconfig = self.config_.enable_editorconfig;
    const inline_vcs_diff = self.config_.inline_vcs_diff;

    if (!std.mem.eql(u8, conf.theme, self.dark_theme.name))
        self.reload_theme(.dark, conf.theme);
    if (!std.mem.eql(u8, conf.light_theme, self.light_theme.name))
        self.reload_theme(.light, conf.light_theme);

    const arena = self.config_arena() catch return;
    if (conf.keybind_os != self.config_.keybind_os or
        conf.keybind_ui_tui != self.config_.keybind_ui_tui or
        conf.keybind_ui_gui != self.config_.keybind_ui_gui)
        self.logger.print("keybind_os and keybind_ui_* changes apply after a restart", .{});

    const T = @import("config");
    @setEvalBranchQuota(10_000);
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, field_type| {
        if (comptime is_reload_skipped_config_field(field_name)) continue;
        const value = &@field(self.config_, field_name);
        const new_value = @field(conf, field_name);
        if (!root.config_eql(T, field_type, value.*, new_value)) {
            if (config_value_dupe(field_type, arena.allocator(), new_value)) |v|
                value.* = v
            else |e|
                self.logger.print_err("config", "reload of {s} failed: {t}", .{ field_name, e });
        }
    }
    if (self.config_.enable_editorconfig != enable_editorconfig)
        self.enable_editorconfig_changed();
    if (self.config_.inline_vcs_diff != inline_vcs_diff)
        tp.self_pid().send(.{ "inline_vcs_diff", self.config_.inline_vcs_diff }) catch {};
    self.run_commands("idle", self.config_.idle_commands);
    need_render(@src());
}

fn config_arena(self: *Self) error{OutOfMemory}!*std.heap.ArenaAllocator {
    if (self.config_bufs) |arena| return arena;
    const arena = try self.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(self.allocator);
    self.config_bufs = arena;
    return arena;
}

fn reload_theme(self: *Self, color_scheme: Widget.Theme.Type, name: []const u8) void {
    const theme_ = Widget.get_theme_by_name(self.allocator, name) orelse {
        self.logger.print("theme not found: {s}", .{name});
        return;
    };
    switch (color_scheme) {
        .dark => {
            self.dark_theme = theme_;
            self.config_.theme = theme_.name;
        },
        .light => {
            self.light_theme = theme_;
            self.config_.light_theme = theme_.name;
        },
    }
    if (color_scheme != self.color_scheme) return;
    self.set_terminal_style(&theme_);
    self.logger.print("theme: {s}", .{theme_.description});
}

const debug_max_frame_rate = 60;

fn effective_frame_rate_for(frame_rate: usize) usize {
    return if (builtin.mode == .debug) @min(frame_rate, debug_max_frame_rate) else frame_rate;
}

fn is_reload_skipped_config_field(comptime name: []const u8) bool {
    for ([_][]const u8{ "theme", "light_theme", "frame_rate" }) |skipped|
        if (std.mem.eql(u8, name, skipped)) return true;
    return false;
}

fn config_value_dupe(T: type, allocator: std.mem.Allocator, value: T) error{OutOfMemory}!T {
    return switch (@typeInfo(T)) {
        .optional => |info| if (value) |v| try config_value_dupe(info.child, allocator, v) else null,
        .pointer => |info| switch (info.size) {
            .slice => {
                const new_value = try allocator.alloc(info.child, value.len);
                for (new_value, value) |*dst, src| dst.* = try config_value_dupe(info.child, allocator, src);
                return new_value;
            },
            else => @compileError("unsupported config type " ++ @typeName(T)),
        },
        else => value,
    };
}

fn maybe_watch_desktop_theme_file(self: *Self) void {
    if (self.config_.desktop_theme_file.len == 0) return;
    self.read_desktop_theme_file() catch |e| {
        self.logger.print_err("tui", "read desktop theme file failed: {t}", .{e});
        return;
    };
    config_watcher.watch(self.config_.desktop_theme_file) catch |e| {
        self.logger.print_err("config_watcher", "watch of desktop theme file failed: {t}", .{e});
    };
}

fn read_desktop_theme_file(self: *Self) !void {
    if (self.config_.desktop_theme_file.len == 0) return;
    const io = root.get_io();
    var file = try std.Io.Dir.openFileAbsolute(io, self.config_.desktop_theme_file, .{ .mode = .read_only });
    defer file.close(io);
    root.record_loaded_file(self.config_.desktop_theme_file);
    const stat = try file.stat(io);
    const theme_name = try self.allocator.alloc(u8, @intCast(stat.size));
    defer self.allocator.free(theme_name);
    _ = try file.readPositionalAll(io, theme_name, 0);
    if (is_json(theme_name))
        return self.import_vscode_theme_file(self.config_.desktop_theme_file, null, .from_theme);
    self.set_desktop_theme_by_name(std.mem.trimEnd(u8, theme_name, "\r\n "), .store);
}

fn is_json(content: []const u8) bool {
    const text = std.mem.trimStart(u8, content, " \t\r\n");
    return std.mem.startsWith(u8, text, "{") or std.mem.startsWith(u8, text, "//") or std.mem.startsWith(u8, text, "/*");
}

fn import_vscode_theme_file(self: *Self, file_path: []const u8, output_path: ?[]const u8, color_scheme: enum { current, from_theme }) !void {
    var theme_ = Widget.load_vscode_theme(self.allocator, file_path) catch return;
    defer Widget.vscode_theme_file.deinit(self.allocator, theme_);
    const suffix = switch (theme_.type) {
        .dark => "-dark",
        .light => "-light",
    };
    if (color_scheme == .from_theme and !std.mem.endsWith(u8, theme_.name, suffix)) {
        const name = try std.mem.concat(self.allocator, u8, &.{ theme_.name, suffix });
        self.allocator.free(theme_.name);
        theme_.name = name;
    }
    Widget.vscode_theme_file.write(self.allocator, theme_, Widget.scopes, output_path) catch return;
    try Widget.add_theme_name(self.allocator, theme_.name);
    return switch (color_scheme) {
        .current => self.set_theme_by_name(theme_.name, .store),
        .from_theme => self.set_desktop_theme(theme_.name, .store),
    };
}

pub fn is_mainview_focused() bool {
    const self = current();
    return self.mini_mode_ == null and self.input_mode_outer_ == null and !is_keyboard_focused() and self.terminal_focus;
}

fn enter_overlay_mode(self: *Self, mode: type, ctx: command.Context) command.Result {
    return self.enter_overlay_mode_create(mode, ctx, .{});
}

fn enter_overlay_mode_create(self: *Self, mode: type, ctx: command.Context, args: anytype) command.Result {
    self.keyboard_focus_outer = self.keyboard_focus;
    clear_keyboard_focus();
    errdefer if (self.keyboard_focus_outer) |widget| if (self.is_live_widget_ptr(widget))
        widget.focus();
    if (self.mini_mode_) |_| try cmds.exit_mini_mode(self, ctx);
    if (self.input_mode_outer_) |_| try cmds.exit_overlay_mode(self, ctx);
    const new_mode = try @call(.auto, mode.create, .{self.allocator} ++ args);
    self.input_mode_outer_ = self.input_mode_;
    self.input_mode_ = new_mode;
    if (self.input_mode_) |*m| m.run_init();
    refresh_hover(@src());
}

fn enter_overlay_mode_with_args(self: *Self, mode: type, ctx: command.Context) command.Result {
    const ctx_: command.Context = .empty_from(ctx);
    self.keyboard_focus_outer = self.keyboard_focus;
    clear_keyboard_focus();
    errdefer if (self.keyboard_focus_outer) |widget| if (self.is_live_widget_ptr(widget))
        widget.focus();
    if (self.mini_mode_) |_| try cmds.exit_mini_mode(self, ctx_);
    if (self.input_mode_outer_) |_| try cmds.exit_overlay_mode(self, ctx_);
    const new_mode = try mode.create_with_args(self.allocator, ctx);
    self.input_mode_outer_ = self.input_mode_;
    self.input_mode_ = new_mode;
    if (self.input_mode_) |*m| m.run_init();
    refresh_hover(@src());
}

fn get_input_mode(self: *Self, mode_name: []const u8) !Mode {
    return keybind.mode(mode_name, self.allocator, .{});
}

fn enter_input_mode(self: *Self, new_mode: Mode, ctx: command.Context) command.Result {
    if (self.mini_mode_) |_| try cmds.exit_mini_mode(self, ctx);
    if (self.input_mode_outer_) |_| try cmds.exit_overlay_mode(self, ctx);
    if (self.input_mode_) |*m| {
        m.deinit();
        self.input_mode_ = null;
    }
    self.input_mode_ = new_mode;
    if (self.input_mode_) |*m| m.run_init();
}

fn switch_input_mode(self: *Self, mode_name: []const u8) !void {
    if (self.input_mode_) |*m| try m.replace(mode_name, self.allocator);
}

fn refresh_input_mode(self: *Self) command.Result {
    const mode = (self.input_mode_ orelse return).mode;
    var new_mode = self.get_input_mode(mode) catch ret: {
        self.logger.print("unknown mode {s}", .{mode});
        break :ret try self.get_input_mode(keybind.default_mode);
    };
    errdefer new_mode.deinit();
    if (self.input_mode_) |*m| {
        m.deinit();
        self.input_mode_ = null;
    }
    self.input_mode_ = new_mode;
    if (self.input_mode_) |*m| m.run_init();
}

const SetThemeAction = enum { none, store };

fn set_theme_by_name(self: *Self, name: []const u8, action: SetThemeAction) !void {
    const theme_ = Widget.get_theme_by_name(self.allocator, name) orelse {
        self.logger.print("theme not found: {s}", .{name});
        return;
    };
    return self.apply_theme(self.color_scheme, theme_, action);
}

fn set_desktop_theme(self: *Self, name: []const u8, action: SetThemeAction) !void {
    const theme_ = Widget.get_theme_by_name(self.allocator, name) orelse {
        self.logger.print("theme not found: {s}", .{name});
        return;
    };
    self.set_color_scheme_(theme_.type);
    return self.apply_theme(theme_.type, theme_, action);
}

fn apply_theme(self: *Self, color_scheme: Widget.Theme.Type, theme_: Widget.Theme, action: SetThemeAction) !void {
    switch (color_scheme) {
        .dark => self.dark_theme = theme_,
        .light => self.light_theme = theme_,
    }
    if (color_scheme == self.color_scheme) {
        need_render(@src());
        self.set_terminal_style(&theme_);
        self.logger.print("theme: {s}", .{theme_.description});
    }
    switch (action) {
        .none => {},
        .store => {
            switch (color_scheme) {
                .dark => self.config_.theme = self.dark_theme.name,
                .light => self.config_.light_theme = self.light_theme.name,
            }
            try save_config();
        },
    }
}

fn set_desktop_theme_by_name(self: *Self, name: []const u8, action: SetThemeAction) void {
    self.logger.print("desktop theme: {s}", .{name});
    const desktop_theme = @import("DesktopTheme.zig").themes.get(name) orelse {
        self.set_desktop_theme(name, action) catch {
            std.log.err("unknown desktop theme '{s}'", .{name});
        };
        return;
    };
    self.set_color_scheme_(desktop_theme.color_scheme);
    self.set_theme_by_name(desktop_theme.theme, action) catch {
        return std.log.err("failed to set '{s}' theme from desktop theme", .{desktop_theme.theme});
    };
    if (@hasDecl(renderer, "set_background_opacity")) self.rdr_.set_background_opacity(desktop_theme.opacity);
}

fn force_color_scheme(self: *Self, color_scheme: Widget.Theme.Type) void {
    self.color_scheme = color_scheme;
    self.color_scheme_locked = true;
    self.set_terminal_style(self.current_theme());
    self.logger.print("color scheme: {t} ({s})", .{ self.color_scheme, self.current_theme().name });
}

pub fn set_color_scheme(color_scheme: Widget.Theme.Type) void {
    const self = current();
    self.set_color_scheme_(color_scheme);
}

fn set_color_scheme_(self: *Self, color_scheme: Widget.Theme.Type) void {
    if (self.color_scheme_locked) return;
    self.color_scheme = color_scheme;
    self.set_terminal_style(self.current_theme());
    self.logger.print("color scheme: {t} ({s})", .{ self.color_scheme, self.current_theme().name });
}

fn current_theme(self: *const Self) *const Widget.Theme {
    return switch (self.color_scheme) {
        .dark => &self.dark_theme,
        .light => &self.light_theme,
    };
}

pub fn get_color_scheme() Widget.Theme.Type {
    const self = current();
    return self.color_scheme;
}

fn toggle_idle_action(self: *Self, action: IdleAction) !bool {
    var enable: bool = true;

    if (self.idle_actions_.items.len == 0)
        try self.idle_actions_.appendSlice(self.allocator, self.config_.idle_actions);

    for (self.idle_actions_.items) |item| if (item == action) {
        enable = false;
    };

    if (enable) {
        (try self.idle_actions_.addOne(self.allocator)).* = action;
    } else {
        for (self.idle_actions_.items, 0..) |item, idx| if (item == action) {
            _ = self.idle_actions_.orderedRemove(idx);
            break;
        };
    }

    self.config_.idle_actions = self.idle_actions_.items;
    try save_config();
    return enable;
}

/// run action the current file's repo dir
fn request_vcs_terminal(self: *Self, action: vcs_repo.TerminalAction) !void {
    const path = try vcs_repo.current_path(self.allocator);
    errdefer self.allocator.free(path);
    try project_manager.request_vcs_repo(path, false);
    if (self.vcs_terminal_request) |request| self.allocator.free(request.path);
    self.vcs_terminal_request = .{ .action = action, .path = path };
}

fn vcs_terminal_repo(self: *Self, m: tp.message) !void {
    const request = self.vcs_terminal_request orelse return;
    var path: []const u8 = undefined;
    var repo_root: []const u8 = undefined;
    const found = if (try m.match(.{ "PRJ", "vcs_repo", tp.extract(&path), tp.extract(&repo_root) }))
        true
    else if (try m.match(.{ "PRJ", "vcs_repo", tp.extract(&path), tp.null_ }))
        false
    else
        return;
    if (!std.mem.eql(u8, path, request.path)) return;
    self.vcs_terminal_request = null;
    defer self.allocator.free(request.path);
    if (!found) return self.logger.print("not in a git repository", .{});
    try vcs_repo.run_in_terminal(request.action, repo_root);
}

const cmds = struct {
    pub const Target = Self;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn restart(_: *Self, _: Ctx) Result {
        if (@import("Vt.zig").Manager.any_busy_terminals())
            return tp.exit("terminal is busy");
        try tp.self_pid().send("restart");
    }
    pub const restart_meta: Meta = .{ .description = "Restart session" };

    pub fn restart_with_sudo(_: *Self, _: Ctx) Result {
        if (@import("Vt.zig").Manager.any_busy_terminals())
            return tp.exit("terminal is busy");
        root.set_restart_with_sudo();
        try tp.self_pid().send("restart");
    }
    pub const restart_with_sudo_meta: Meta = .{
        .description = switch (builtin.os.tag) {
            .windows, .macos => &.{},
            else => "Restart with sudo",
        },
    };

    pub fn force_terminate(self: *Self, _: Ctx) Result {
        self.deinit();
        root.print_exit_status({}, "FORCE TERMINATE");
        root.exit(99);
    }
    pub const force_terminate_meta: Meta = .{ .description = "Force quit without saving" };

    pub fn force_crash_dump(_: *Self, _: Ctx) Result {
        @panic("user forced crash dump");
    }
    pub const force_crash_dump_meta: Meta = .{
        .description = if (builtin.mode == .debug) "Force a crash dump" else &.{},
    };

    pub fn show_crash_dialog(_: *Self, _: Ctx) Result {
        var buf: [64]u8 = undefined;
        return open_confirm(.{
            .message = crash_dialog_message,
            .choices = &.{.{
                .label = "Keep crash log in a buffer",
                .action = .{ .bytes = cbor.fmt(&buf, .{ "cmd", "cleanup_crash_log", .{} }) },
            }},
            .cancel_label = "Keep crash.log on disk",
        });
    }
    pub const show_crash_dialog_meta: Meta = .{};

    pub fn conpty_download(_: *Self, ctx: Ctx) Result {
        var action: conpty_downloader.Action = undefined;
        if (!try ctx.args.match(.{tp.extract(&action)})) return error.InvalidConptyDownloadArgument;
        try conpty_downloader.run(action);
    }
    pub const conpty_download_meta: Meta = .{ .arguments = &.{.string} };

    pub fn inject_input(self: *Self, ctx: Ctx) Result {
        var buf: [tp.max_message_size]u8 = undefined;
        const m = try copy_input_event(&buf, ctx.args);
        var event: input.Event = 0;
        var keypress: input.Key = 0;
        var keypress_shifted: input.Key = 0;
        var text: []const u8 = "";
        var modifiers: input.Mods = 0;
        if (!try m.match(.{
            "I",
            tp.extract(&event),
            tp.extract(&keypress),
            tp.extract(&keypress_shifted),
            tp.extract(&text),
            tp.extract(&modifiers),
            tp.more,
        }))
            return error.NotAnInputEvent;
        dispatch_input(self, m.buf);
    }
    pub const inject_input_meta: Meta = .{};

    pub fn inject_mouse(self: *Self, ctx: Ctx) Result {
        var buf: [tp.max_message_size]u8 = undefined;
        const m = try copy_input_event(&buf, ctx.args);
        var event_type: MouseEvent.Type = undefined;
        var btn: MouseEvent.Button = .none;
        var coord: MouseEvent.Coord = undefined;
        var modifiers: MouseEvent.Modifiers = .{};
        if (!try m.match(.{
            tp.extract(&event_type),
            tp.extract(&btn),
            tp.extract(&coord),
            tp.extract(&modifiers),
        }))
            return error.NotAMouseEvent;
        switch (event_type) {
            .drag => dispatch_mouse_drag(self, coord, m.buf),
            else => dispatch_mouse(self, coord, m.buf),
        }
    }
    pub const inject_mouse_meta: Meta = .{};

    pub fn inject_flush_input(self: *Self, _: Ctx) Result {
        return self.dispatch_flush_input_event();
    }
    pub const inject_flush_input_meta: Meta = .{};

    pub fn inject_need_render(_: *Self, _: Ctx) Result {
        need_render(@src());
    }
    pub const inject_need_render_meta: Meta = .{};

    pub fn set_tab_width(self: *Self, ctx: Ctx) Result {
        var tab_width: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&tab_width)}))
            return enter_mini_mode(self, @import("mode/mini/tab_width.zig"), Ctx.fmt(.{"set_tab_width"}));

        self.config_.tab_width = tab_width;
        self.session_tab_width = null;
        command.executeName("set_editor_tab_width", ctx) catch {};
        try save_config();
        self.logger.print("tab width {}", .{tab_width});
    }
    pub const set_tab_width_meta: Meta = .{
        .description = "Set tab width",
        .arguments = &.{.integer},
    };

    pub fn set_buffer_tab_width(self: *Self, ctx: Ctx) Result {
        var tab_width: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&tab_width)}))
            return enter_mini_mode(self, @import("mode/mini/tab_width.zig"), Ctx.fmt(.{"set_buffer_tab_width"}));

        command.executeName("set_editor_tab_width", ctx) catch {};
        self.logger.print("buffer tab width {}", .{tab_width});
    }
    pub const set_buffer_tab_width_meta: Meta = .{
        .description = "Set tab width for current buffer",
        .arguments = &.{.integer},
    };

    pub fn set_session_tab_width(self: *Self, ctx: Ctx) Result {
        var tab_width: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&tab_width)}))
            return enter_mini_mode(self, @import("mode/mini/tab_width.zig"), Ctx.fmt(.{"set_session_tab_width"}));

        self.session_tab_width = tab_width;
        command.executeName("set_editor_tab_width", ctx) catch {};
        self.logger.print("session tab width {}", .{tab_width});
    }
    pub const set_session_tab_width_meta: Meta = .{
        .description = "Set tab width for current session",
        .arguments = &.{.integer},
    };

    pub fn import_vscode_theme(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var output_path: []const u8 = undefined;
        const output: ?[]const u8 = if (try ctx.args.match(.{tp.extract(&file_path)}))
            null
        else if (try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&output_path) }))
            output_path
        else
            return tp.exit_error(error.InvalidImportVscodeThemeArgument, null);
        return self.import_vscode_theme_file(file_path, output, .current);
    }
    pub const import_vscode_theme_meta: Meta = .{ .arguments = &.{.string} };

    pub fn set_theme(self: *Self, ctx: Ctx) Result {
        var name: []const u8 = undefined;
        if (try ctx.args.match(.{tp.extract(&name)}))
            return self.set_theme_by_name(name, .store);
        if (try ctx.args.match(.{ tp.extract(&name), "no_store" }))
            return self.set_theme_by_name(name, .none);

        return tp.exit_error(error.InvalidSetThemeArgument, null);
    }
    pub const set_theme_meta: Meta = .{ .arguments = &.{.string} };

    pub fn theme_next(self: *Self, _: Ctx) Result {
        var name = self.current_theme().name;
        while (true) {
            name = Widget.get_next_theme_by_name(name);
            const theme_ = Widget.get_theme_by_name(self.allocator, name) orelse @panic("unknown theme");
            if (theme_.type == self.color_scheme)
                return self.set_theme_by_name(name, .store);
        }
    }
    pub const theme_next_meta: Meta = .{ .description = "Next color theme" };

    pub fn theme_prev(self: *Self, _: Ctx) Result {
        var name = self.current_theme().name;
        while (true) {
            name = Widget.get_prev_theme_by_name(name);
            const theme_ = Widget.get_theme_by_name(self.allocator, name) orelse @panic("unknown theme");
            if (theme_.type == self.color_scheme)
                return self.set_theme_by_name(name, .store);
        }
    }
    pub const theme_prev_meta: Meta = .{ .description = "Previous color theme" };

    pub fn toggle_whitespace_mode(self: *Self, _: Ctx) Result {
        self.config_.whitespace_mode = switch (self.config_.whitespace_mode) {
            .none => .indent,
            .indent => .leading,
            .leading => .eol,
            .eol => .tabs,
            .tabs => .external,
            .external => .visible,
            .visible => .full,
            .full => .none,
        };
        try save_config();
        var buf: [32]u8 = undefined;
        const m = try tp.message.fmtbuf(&buf, .{ "whitespace_mode", self.config_.whitespace_mode });
        _ = try self.send_widgets(tp.self_pid(), m);
        self.logger.print("whitespace rendering {t}", .{self.config_.whitespace_mode});
    }
    pub const toggle_whitespace_mode_meta: Meta = .{ .description = "Next whitespace mode" };

    pub fn toggle_highlight_columns(self: *Self, _: Ctx) Result {
        defer self.logger.print("highlight columns {s}", .{if (self.highlight_columns_.len > 0) "enabled" else "disabled"});
        self.highlight_columns_ = if (self.highlight_columns_.len > 0) &.{} else self.highlight_columns_configured;
        self.config_.highlight_columns_enabled = self.highlight_columns_.len > 0;
        try save_config();
    }
    pub const toggle_highlight_columns_meta: Meta = .{ .description = "Toggle highlight columns" };

    pub fn toggle_highlight_current_line(self: *Self, _: Ctx) Result {
        const editor = self.config_.highlight_current_line;
        const gutter = self.config_.highlight_current_line_gutter;
        self.config_.highlight_current_line, self.config_.highlight_current_line_gutter = if (editor and gutter)
            .{ true, false }
        else if (editor)
            .{ false, true }
        else if (gutter)
            .{ false, false }
        else
            .{ true, true };
        defer self.logger.print("highlight current line {s}", .{
            if (self.config_.highlight_current_line)
                if (self.config_.highlight_current_line_gutter) "enabled" else "editor only"
            else if (self.config_.highlight_current_line_gutter) "gutter only" else "disabled",
        });
        try save_config();
    }
    pub const toggle_highlight_current_line_meta: Meta = .{ .description = "Toggle highlight current line" };

    pub fn toggle_centered_view(self: *Self, _: Ctx) Result {
        defer self.logger.print("centered view {s}", .{if (self.config_.centered_view) "enabled" else "disabled"});
        self.config_.centered_view = !self.config_.centered_view;
        try save_config();
        resize();
    }
    pub const toggle_centered_view_meta: Meta = .{ .description = "Toggle centered view" };

    pub fn toggle_completion_style(self: *Self, _: Ctx) Result {
        self.config_.completion_style = switch (self.config_.completion_style) {
            .palette => .dropdown,
            .dropdown => .palette,
        };
        defer self.logger.print("completion style {t}", .{self.config_.completion_style});
        try save_config();
        resize();
    }
    pub const toggle_completion_style_meta: Meta = .{ .description = "Toggle completion style" };

    pub fn toggle_completion_trigger(self: *Self, _: Ctx) Result {
        self.config_.completion_trigger = switch (self.config_.completion_trigger) {
            .manual => .automatic,
            .automatic => .manual,
            .every_keystroke => .manual,
        };
        defer self.logger.print("{t} completion", .{self.config_.completion_trigger});
        try save_config();
        resize();
    }
    pub const toggle_completion_trigger_meta: Meta = .{ .description = "Toggle auto completion" };

    pub fn toggle_completion_insert_mode(self: *Self, _: Ctx) Result {
        self.config_.completion_insert_mode = switch (self.config_.completion_insert_mode) {
            .insert => .replace,
            .replace => .insert,
        };
        defer self.logger.print("completion insert mode {t}", .{self.config_.completion_insert_mode});
        try save_config();
        resize();
    }
    pub const toggle_completion_insert_mode_meta: Meta = .{ .description = "Toggle completion insert mode" };

    pub fn set_completion_insert_mode(self: *Self, ctx: Ctx) Result {
        if (!try ctx.args.match(.{tp.extract(&self.config_.completion_insert_mode)}))
            return error.InvalidSetCompletionInsertModeArgument;
    }
    pub const set_completion_insert_mode_meta: Meta = .{ .arguments = &.{.string} };

    pub fn toggle_completion_info(self: *Self, _: Ctx) Result {
        self.config_.completion_info_mode = switch (self.config_.completion_info_mode) {
            .none => .box,
            .box => .none,
            .panel => blk: {
                if (mainview()) |mv| mv.hide_info_view_panel();
                break :blk .box;
            },
        };
        defer self.logger.print("completion info {s}", .{switch (self.config_.completion_info_mode) {
            .none => "disabled",
            .box => "enabled",
            .panel => "panel",
        }});
        try save_config();
        resize();
    }
    pub const toggle_completion_info_meta: Meta = .{ .description = "Toggle completion item info display" };

    pub fn toggle_hover_info_mode(self: *Self, _: Ctx) Result {
        self.config_.hover_info_mode = switch (self.config_.hover_info_mode) {
            .box => .panel,
            .panel => blk: {
                if (mainview()) |mv| mv.hide_info_view_panel();
                break :blk .box;
            },
        };
        defer self.logger.print("hover info mode {t}", .{self.config_.hover_info_mode});
        try save_config();
        resize();
    }
    pub const toggle_hover_info_mode_meta: Meta = .{ .description = "Toggle hover info display" };

    pub fn toggle_code_action_indicator_mode(self: *Self, _: Ctx) Result {
        self.config_.code_action_indicator_mode = switch (self.config_.code_action_indicator_mode) {
            .any => .quickfix_on_line,
            .quickfix_on_line => .none,
            .none => .any,
        };
        defer self.logger.print("code action indicator mode {t}", .{self.config_.code_action_indicator_mode});
        try save_config();
        need_render(@src());
    }
    pub const toggle_code_action_indicator_mode_meta: Meta = .{ .description = "Toggle code action indicator" };

    pub fn toggle_keybind_hints(self: *Self, _: Ctx) Result {
        _ = self.set_hint_mode(switch (self.hint_mode) {
            .none => .mode,
            .mode => .global,
            .global => .all,
            .all => .none,
        });
        if (self.hint_mode == .global) {
            const globals = try keybind.current_global_bindings(self.allocator, .all);
            defer self.allocator.free(globals);
            if (globals.len == 0) return self.logger.print("keybind hints global (no global keybinds)", .{});
        }
        switch (self.hint_mode) {
            .none => self.logger.print("showing context specific key hints", .{}),
            .mode => self.logger.print("showing key hints for current mode", .{}),
            .global => self.logger.print("showing key hints for global keys", .{}),
            .all => self.logger.print("showing all key hints", .{}),
        }
    }
    pub const toggle_keybind_hints_meta: Meta = .{ .description = "Toggle key hints mode" };

    pub fn set_keybind_hints_mode(self: *Self, ctx: Ctx) Result {
        var name: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&name)})) return error.InvalidSetKeybindHintsModeArgument;
        const new_mode = std.meta.stringToEnum(HintMode, name) orelse
            return error.InvalidSetKeybindHintsModeArgument;
        const previous = self.set_hint_mode(new_mode);
        if (ctx.reply) |reply| try reply.send(.{ "keybind_hints_mode", previous, new_mode }).check();
    }
    pub const set_keybind_hints_mode_meta: Meta = .{ .arguments = &.{.string} };

    pub fn open_main_menu(_: *Self, _: Ctx) Result {
        if (mainview()) |mv| if (mv.menu_bar) |bar| if (bar.is_visible())
            return bar.open_first();
        const anchor: MenuPopup.Anchor = if (MenuButton.find_visible(null)) |btn| MenuButton.anchor(btn) else .at(.{});
        return open_menu(&@import("menu/Main.zig").menu, anchor, null);
    }
    pub const open_main_menu_meta: Meta = .{ .description = "Open menu" };

    pub fn toggle_menu(self: *Self, _: Ctx) Result {
        self.config_.show_menu = switch (self.config_.show_menu) {
            .none => .left,
            .left => .right,
            .right => .bar,
            .bar => .none,
        };
        defer self.logger.print("show menu {t}", .{self.config_.show_menu});
        if (mainview()) |mv| mv.update_menu_bar_visibility();
        try save_config();
        resize();
    }
    pub const toggle_menu_meta: Meta = .{ .description = "Toggle menu" };

    pub fn toggle_command_logging(_: *Self, _: Ctx) Result {
        command.log_execute = !command.log_execute;
    }
    pub const toggle_command_logging_meta: Meta = .{ .description = "Toggle logging of executed commands" };

    pub fn scroll_keybind_hints(_: *Self, _: Ctx) Result {
        @import("keyhints.zig").scroll();
    }
    pub const scroll_keybind_hints_meta: Meta = .{ .description = "Scroll keybind hints" };

    pub fn toggle_keybind_hints_details(self: *Self, _: Ctx) Result {
        self.config_.keyhints_details = switch (self.config_.keyhints_details) {
            .auto => .shown,
            .shown => .hidden,
            .hidden => .auto,
        };
        defer self.logger.print("key hints details {t}", .{self.config_.keyhints_details});
        try save_config();
        need_render(@src());
    }
    pub const toggle_keybind_hints_details_meta: Meta = .{ .description = "Toggle key hints details" };

    pub fn toggle_prefix_keyhints(self: *Self, _: Ctx) Result {
        try self.toggle_keyhints_option("enable_prefix_keyhints", "prefix");
    }
    pub const toggle_prefix_keyhints_meta: Meta = .{ .description = "Toggle prefix key hints" };

    pub fn toggle_minimode_keyhints(self: *Self, _: Ctx) Result {
        try self.toggle_keyhints_option("enable_minimode_keyhints", "mini mode");
    }
    pub const toggle_minimode_keyhints_meta: Meta = .{ .description = "Toggle mini mode key hints" };

    pub fn toggle_overlay_keyhints(self: *Self, _: Ctx) Result {
        try self.toggle_keyhints_option("enable_overlay_keyhints", "overlay");
    }
    pub const toggle_overlay_keyhints_meta: Meta = .{ .description = "Toggle overlay key hints" };

    pub fn toggle_panel_keyhints(self: *Self, _: Ctx) Result {
        try self.toggle_keyhints_option("enable_panel_keyhints", "panel");
    }
    pub const toggle_panel_keyhints_meta: Meta = .{ .description = "Toggle panel key hints" };

    pub fn toggle_auto_find(self: *Self, _: Ctx) Result {
        defer self.logger.print("auto find {s}", .{if (self.config_.enable_auto_find) "enabled" else "disabled"});
        self.config_.enable_auto_find = !self.config_.enable_auto_find;
        try save_config();
    }
    pub const toggle_auto_find_meta: Meta = .{ .description = "Toggle auto find mode" };

    pub fn toggle_auto_highlight_references(self: *Self, _: Ctx) Result {
        const enabled = try self.toggle_idle_action(.highlight_references);
        self.logger.print("auto highlight references {s}", .{if (enabled) "enabled" else "disabled"});
    }
    pub const toggle_auto_highlight_references_meta: Meta = .{ .description = "Toggle auto highlight references" };

    pub fn toggle_auto_hover(self: *Self, _: Ctx) Result {
        const enabled = try self.toggle_idle_action(.hover);
        self.logger.print("auto hover {s}", .{if (enabled) "enabled" else "disabled"});
    }
    pub const toggle_auto_hover_meta: Meta = .{ .description = "Toggle auto hover" };

    pub fn force_color_scheme(self: *Self, ctx: Ctx) Result {
        self.force_color_scheme(if (try ctx.args.match(.{"dark"}))
            .dark
        else if (try ctx.args.match(.{"light"}))
            .light
        else
            .dark);
    }
    pub const force_color_scheme_meta: Meta = .{ .arguments = &.{.string} };

    pub fn set_color_scheme(self: *Self, ctx: Ctx) Result {
        self.force_color_scheme(if (try ctx.args.match(.{"dark"}))
            .dark
        else if (try ctx.args.match(.{"light"}))
            .light
        else
            .dark);
    }
    pub const set_color_scheme_meta: Meta = .{ .arguments = &.{.string} };

    pub fn toggle_color_scheme(self: *Self, _: Ctx) Result {
        self.force_color_scheme(switch (self.color_scheme) {
            .dark => .light,
            .light => .dark,
        });
    }
    pub const toggle_color_scheme_meta: Meta = .{ .description = "Toggle dark/light color scheme" };

    pub fn toggle_input_mode(self: *Self, _: Ctx) Result {
        var it = std.mem.splitScalar(u8, self.config_.input_mode, '/');
        self.config_.input_mode = it.first();

        const namespaces = keybind.get_namespaces(self.allocator) catch |e| return tp.exit_error(e, @errorReturnTrace());
        defer {
            for (namespaces) |namespace| self.allocator.free(namespace);
            self.allocator.free(namespaces);
        }
        const arena = (try self.config_arena()).allocator();
        var found = false;
        self.config_.input_mode = blk: for (namespaces) |namespace| {
            if (found) break :blk try arena.dupe(u8, namespace);
            if (std.mem.eql(u8, namespace, self.config_.input_mode))
                found = true;
        } else try arena.dupe(u8, namespaces[0]);

        try save_config();
        self.logger.print("input mode {s}", .{self.config_.input_mode});
        try keybind.set_namespace(self.config_.input_mode);
        self.show_keybind_load_failures();
        return self.refresh_input_mode();
    }
    pub const toggle_input_mode_meta: Meta = .{ .description = "Switch input mode" };

    pub fn enter_mode(self: *Self, ctx: Ctx) Result {
        var mode: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&mode)}))
            return tp.exit_error(error.InvalidEnterModeArgument, null);

        var new_mode = self.get_input_mode(mode) catch ret: {
            self.logger.print("unknown mode {s}", .{mode});
            break :ret try self.get_input_mode(keybind.default_mode);
        };
        errdefer new_mode.deinit();

        if (!self.delayed_init_done) {
            if (self.delayed_init_input_mode) |*m| m.deinit();
            self.delayed_init_input_mode = new_mode;
            return;
        }
        if (self.mini_mode_ == null) if (self.input_mode_outer_) |*outer| {
            // keep the overlay open and replace the mode below it
            outer.deinit();
            self.input_mode_outer_ = new_mode;
            if (self.input_mode_outer_) |*m| m.run_init();
            return;
        };
        return self.enter_input_mode(new_mode, .empty_from(ctx));
    }
    pub const enter_mode_meta: Meta = .{ .arguments = &.{.string} };

    pub fn switch_mode(self: *Self, ctx: Ctx) Result {
        if (!self.delayed_init_done) return;

        var mode: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&mode)}))
            return tp.exit_error(error.InvalidSwitchModeArgument, null);

        return self.switch_input_mode(mode);
    }
    pub const switch_mode_meta: Meta = .{ .arguments = &.{.string} };

    pub fn enter_mode_default(self: *Self, _: Ctx) Result {
        return enter_mode(self, .fmt(.{keybind.default_mode}));
    }
    pub const enter_mode_default_meta: Meta = .{};

    pub fn open_command_palette(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/command_palette.zig").Type, ctx);
    }
    pub const open_command_palette_meta: Meta = .{ .description = "Command palette" };

    pub fn open_file_tree(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode_with_args(@import("mode/overlay/file_tree_palette.zig").Type, ctx);
    }
    pub const open_file_tree_meta: Meta = .{
        .description = "Open file tree",
        .arguments = &.{.string},
    };

    pub fn open_directory(self: *Self, ctx: Ctx) Result {
        var dir_path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&dir_path)}))
            return error.InvalidOpenDirectoryArgument;
        const project = tp.env.get().str("project");
        if (std.mem.eql(u8, dir_path, project))
            return self.enter_overlay_mode_with_args(@import("mode/overlay/file_tree_palette.zig").Type, .empty());
        const in_project = project.len > 0 and dir_path.len > project.len and
            std.mem.startsWith(u8, dir_path, project) and dir_path[project.len] == std.fs.path.sep;
        return confirm_open_directory(dir_path, if (in_project) dir_path[project.len + 1 ..] else null);
    }
    pub const open_directory_meta: Meta = .{
        .description = "Open directory as project or in the file tree",
        .arguments = &.{.string},
    };

    pub fn confirm_open_project(_: *Self, ctx: Ctx) Result {
        var dir_path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&dir_path)}))
            return error.InvalidConfirmOpenProjectArgument;
        if (std.mem.eql(u8, dir_path, tp.env.get().str("project"))) return;
        return confirm_open_directory(dir_path, null);
    }
    pub const confirm_open_project_meta: Meta = .{
        .description = "Offer to open directory as project",
        .arguments = &.{.string},
    };

    pub fn get_instance_info(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        const project = tp.env.get().str("project");
        const rsp = try project_manager.request_open_projects(self.allocator);
        defer self.allocator.free(rsp.buf);
        var background: std.ArrayList([]const u8) = .empty;
        defer background.deinit(self.allocator);
        var iter = rsp.buf;
        var count = try cbor.decodeArrayHeader(&iter);
        while (count > 0) : (count -= 1) {
            var project_directory: []const u8 = undefined;
            if (!try cbor.matchValue(&iter, cbor.extract(&project_directory))) return error.InvalidOpenProjectsReply;
            if (!std.mem.eql(u8, project_directory, project)) try background.append(self.allocator, project_directory);
        }
        try reply.send(.{ "instance_info", root.get_pid(), project, background.items }).check();
    }
    pub const get_instance_info_meta: Meta = .{};

    /// ["log", time, level, source, message] for the last count entries of the log
    /// time is in microseconds since the epoch, long messages are truncated
    pub fn get_log(_: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var count: usize = std.math.maxInt(usize);
        if (!(try ctx.args.match(.{}) or try ctx.args.match(.{tp.extract(&count)})))
            return error.InvalidGetLogArgument;
        const log_entries = logview.entries();
        try send_log_entries(reply, log_entries[log_entries.len -| count..]).check();
    }
    pub const get_log_meta: Meta = .{ .arguments = &.{.integer} };

    /// scubscribe to all new log message events and optionally n previous events
    /// the subscription continues until the client disconnects
    pub fn follow_log(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var count: usize = 0;
        if (!(try ctx.args.match(.{}) or try ctx.args.match(.{tp.extract(&count)})))
            return error.InvalidFollowLogArgument;
        const log_entries = logview.entries();
        try send_log_entries(reply, log_entries[log_entries.len -| count..]).check();
        try self.log_followers.append(self.allocator, reply);
    }
    pub const follow_log_meta: Meta = .{ .arguments = &.{.integer} };

    /// ["trace", "recv"|"send", peer_instance_id, peer_name, message] for every message the actor receives or sends
    /// ["trace", "exit", null, "", message] when it exits
    /// the subscription continues until the client disconnects
    /// a message too large for one reply is sent as ["too_large", bytes]
    pub fn follow_trace(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: tp.piid = undefined;
        if (!try ctx.args.match(.{tp.piid.extractCoerce(&id)})) return error.InvalidFollowTraceArgument;
        const name = try actor_name(self.allocator, id) orelse return error.ActorNotFound;
        defer self.allocator.free(name);
        // tracing an actor that carries the replies would trace its own stream
        if (id == tp.self_pid().instance_id()) return error.CannotTraceTheTui;
        for ([_][]const u8{ "RcServer", "endpoint_connection", "proxy" }) |stream_actor|
            if (std.mem.eql(u8, name, stream_actor)) return error.CannotTraceRemoteControlActors;
        tp.tap_instance(id);
        try self.trace_followers.append(self.allocator, .{ .reply = reply, .target = id });
    }
    pub const follow_trace_meta: Meta = .{ .arguments = &.{.integer} };

    /// TUI: ["screen", cols, rows], ["cursor", row, col, visible, shape] and ["line", row, text] for each row
    /// of the last frame sent to the terminal (1-based, trailing spaces trimmed)
    /// GUI: raw pixels as ["screenshot", idx, bytes] chunks and ["screenshot", count, "done", format, width, height],
    /// which the client saves as a PNG
    pub fn get_screen(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        if (!try ctx.args.match(.{})) return error.InvalidGetScreenArgument;
        if (comptime !@hasDecl(renderer, "last_frame")) {
            // the GUI composites on the GPU, so it sends a PNG screenshot instead (the client saves it)
            if (comptime !@hasDecl(renderer, "request_screenshot_reply")) return error.GetScreenNotSupported;
            self.rdr_.request_screenshot_reply(reply.piid, reply.id);
            return ctx.set_async_response();
        }
        const frame = self.rdr_.last_frame();
        const frame_screen = frame.screen;
        try reply.send(.{ "screen", frame_screen.width, frame_screen.height }).check();
        if (frame.cursor) |cursor|
            try reply.send(.{ "cursor", cursor.row + 1, cursor.col + 1, true, cursor.shape }).check()
        else
            try reply.send(.{ "cursor", null, null, false, null }).check();
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        for (0..frame_screen.height) |row| {
            line.clearRetainingCapacity();
            for (frame_screen.buf[row * frame_screen.width ..][0..frame_screen.width]) |cell| {
                if (cell.skipped) continue;
                try line.appendSlice(self.allocator, if (cell.char.items.len > 0) cell.char.items else " ");
            }
            try reply.send(.{ "line", row + 1, std.mem.trimEnd(u8, line.items, " ") }).check();
        }
    }
    pub const get_screen_meta: Meta = .{};

    /// ["actor", instance_id, name] for each live actor
    pub fn get_actors(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        if (!try ctx.args.match(.{})) return error.InvalidGetActorsArgument;
        const instances = try tp.live_instances(self.allocator);
        defer tp.free_instances(self.allocator, instances);
        for (instances) |instance| try reply.send(.{ "actor", instance.id, instance.name }).check();
    }
    pub const get_actors_meta: Meta = .{};

    /// replies "ok" after tui handled every message that was queued before
    /// the sync, and every message queue by those message handlers
    pub fn sync(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        try tp.self_pid().send(.{ "sync", self.messages_handled, reply.piid, reply.id });
        ctx.set_async_response();
    }
    pub const sync_meta: Meta = .{};

    pub fn get_commands(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        const hints = if (self.input_mode_) |*mode| mode.keybind_hints() else null;
        for (command.registered()) |cmd_| if (cmd_) |cmd| {
            const hint = if (hints) |h| h.get(cmd.name) orelse "" else "";
            try reply.send(.{ "command", cmd.name, cmd.meta.description, cmd.meta.arguments, hint }).check();
        };
    }
    pub const get_commands_meta: Meta = .{};

    pub fn insert_command_name(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/list_all_commands_palette.zig").Type, ctx);
    }
    pub const insert_command_name_meta: Meta = .{ .description = "Show active keybindings" };

    pub fn find_file(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/open_recent.zig").Type, ctx);
    }
    pub const find_file_meta: Meta = .{ .description = "Find file" };

    pub fn search_lines(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/line_search_palette.zig").Type, ctx);
    }
    pub const search_lines_meta: Meta = .{ .description = "Search lines in buffer" };

    pub fn open_recent(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/open_recent.zig").Type, ctx);
    }
    pub const open_recent_meta: Meta = .{ .description = "Open recent" };

    pub fn last_palette(self: *Self, _: Ctx) Result {
        const palette = self.last_palette orelse {
            self.logger.print("no previously used palette", .{});
            return;
        };
        // closing an open palette may call set_last_palette and free palette.ctx
        const args = try palette.ctx.args.clone(self.allocator);
        defer self.allocator.free(args.buf);
        const ctx: command.Context = .{ .io = palette.ctx.io, .now = palette.ctx.now, .args = args };
        switch (palette.type_) {
            .open_recent => return self.enter_overlay_mode_with_args(@import("mode/overlay/open_recent.zig").Type, ctx),
            .vcs_status => return self.enter_overlay_mode_with_args(@import("mode/overlay/vcs_status.zig").Type, ctx),
        }
    }
    pub const last_palette_meta: Meta = .{ .description = "Open last used palette" };

    pub fn show_vcs_status(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var line: usize = undefined;
        if (try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&line) }))
            return self.enter_overlay_mode_with_args(@import("mode/overlay/vcs_status.zig").Type, ctx);
        return self.enter_overlay_mode(@import("mode/overlay/vcs_status.zig").Type, ctx);
    }
    pub const show_vcs_status_meta: Meta = .{ .description = "Show git status" };

    pub fn vcs_commit(self: *Self, _: Ctx) Result {
        return self.request_vcs_terminal(.commit);
    }
    pub const vcs_commit_meta: Meta = .{ .description = "Git commit" };

    pub fn vcs_commit_all(self: *Self, _: Ctx) Result {
        return self.request_vcs_terminal(.commit_all);
    }
    pub const vcs_commit_all_meta: Meta = .{ .description = "Git commit --all" };

    pub fn vcs_amend(self: *Self, _: Ctx) Result {
        return self.request_vcs_terminal(.amend);
    }
    pub const vcs_amend_meta: Meta = .{ .description = "Git commit --amend" };

    pub fn vcs_fetch(self: *Self, _: Ctx) Result {
        return self.request_vcs_terminal(.fetch);
    }
    pub const vcs_fetch_meta: Meta = .{ .description = "Git fetch" };

    pub fn vcs_push(self: *Self, _: Ctx) Result {
        return self.request_vcs_terminal(.push);
    }
    pub const vcs_push_meta: Meta = .{ .description = "Git push" };

    pub fn vcs_revert(self: *Self, ctx: Ctx) Result {
        var kind: VcsRevert = undefined;
        var arg: []const u8 = undefined;
        var repo_root: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&kind), tp.extract(&arg), tp.extract(&repo_root) }))
            return error.InvalidVcsRevertArgument;
        switch (kind) {
            .file => try project_manager.request_vcs_update_index(repo_root, .revert, &.{arg}),
            .hunk => try project_manager.request_vcs_apply_patch(repo_root, .revert, arg),
            .untracked => {
                const directory = std.mem.endsWith(u8, arg, "/");
                try MainView.apply_single_file_operation(self.allocator, .{
                    .kind = .delete,
                    .path = if (directory) arg[0 .. arg.len - 1] else arg,
                    .conflict = .overwrite,
                    .scope = if (directory) .recursive else .file,
                }, .{ .confirmed = true });
            },
        }
        return cmds.last_palette(self, .empty_from(ctx));
    }
    pub const vcs_revert_meta: Meta = .{ .arguments = &.{ .string, .string, .string } };

    pub fn open_recent_project(_: *Self, _: Ctx) Result {
        try project_manager.request_recent_projects();
    }
    pub const open_recent_project_meta: Meta = .{ .description = "Open project" };

    pub fn switch_buffers(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/buffer_palette.zig").Type, ctx);
    }
    pub const switch_buffers_meta: Meta = .{ .description = "Switch buffers" };

    pub fn add_task(self: *Self, ctx: Ctx) Result {
        var task: []const u8 = undefined;
        if (try ctx.args.match(.{tp.extract(&task)}))
            return call_add_task(task);

        return enter_mini_mode(self, struct {
            pub const Type = @import("mode/mini/text_input.zig").Create(@This());
            pub const create = Type.create;
            pub fn name(_: *Type) []const u8 {
                return @import("mode/overlay/task_palette.zig").name;
            }
            pub fn select(self_: *Type) void {
                if (self_.mini_editor.bytes().len == 0) return;
                @import("mode/overlay/task_palette.zig").run_task(.normal, self_.mini_editor.bytes()) catch {};
                command.executeName("exit_mini_mode", .empty()) catch {};
            }
        }, ctx);
    }
    pub const add_task_meta: Meta = .{
        .description = "Add new task",
        .arguments = &.{.string},
        .icon = "",
    };

    fn call_add_task(task: []const u8) void {
        project_manager.add_task(task) catch |e| {
            const logger = log.logger("tui");
            logger.err("add_task", e);
            logger.deinit();
        };
    }

    pub fn run_task(self: *Self, ctx: Ctx) Result {
        var task: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&task)}))
            return self.enter_overlay_mode(@import("mode/overlay/task_palette.zig").Type, .empty_from(ctx));
        const cmd = @import("expansion.zig").expand(self.allocator, task) catch |e| switch (e) {
            error.Unavailable, error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(cmd);
        call_add_task(task);
        var buffer_name: std.Io.Writer.Allocating = .init(self.allocator);
        defer buffer_name.deinit();
        buffer_name.writer.print("*{s}*", .{cmd}) catch {};
        var buf: [tp.max_message_size]u8 = undefined;
        try command.executeName("create_scratch_buffer", try command.fmtbuf(&buf, .{ buffer_name.written(), "", "conf" }));
        tp.self_pid().send(.{ "cmd", "shell_execute_stream", .{cmd} }) catch |e| self.logger.err("task", e);
    }
    pub const run_task_meta: Meta = .{
        .description = "Run a task",
        .arguments = &.{.string},
    };

    pub fn run_task_in_terminal(self: *Self, ctx: Ctx) Result {
        var buf: [tp.max_message_size]u8 = undefined;
        std.log.debug("run_task_in_terminal: {s}", .{if (ctx.args.buf.len > 0) ctx.args.to_json(&buf) catch "(error)" else "(none)"});
        var task: []const u8 = undefined;
        var on_exit: @import("config").TerminalOnExit = self.config_.terminal_on_exit;
        if (!(try ctx.args.match(.{tp.extract(&task)}) or
            try ctx.args.match(.{ tp.extract(&task), tp.extract(&on_exit) }))) return;
        command.executeName("open_terminal", try command.fmtbuf(&buf, .{ task, on_exit })) catch
            return;
        call_add_task(task);
    }
    pub const run_task_in_terminal_meta: Meta = .{
        .description = "Run a task in terminal",
        .arguments = &.{.string},
    };

    pub fn delete_task(_: *Self, ctx: Ctx) Result {
        var task: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&task)}))
            return error.InvalidDeleteTaskArgument;
        project_manager.delete_task(task) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }
    pub const delete_task_meta: Meta = .{};

    pub fn change_theme(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/theme_palette.zig").Type, ctx);
    }
    pub const change_theme_meta: Meta = .{ .description = "Change color theme" };

    pub fn change_fontface(self: *Self, _: Ctx) Result {
        if (comptime @hasDecl(renderer, "get_fontfaces"))
            self.rdr_.get_fontfaces()
        else
            self.logger.print("change_fontface not supported", .{});
    }
    pub const change_fontface_meta: Meta = .{
        .description = if (@hasDecl(renderer, "get_fontfaces")) "Change font" else &.{},
    };

    pub fn save_screenshot(self: *Self, ctx: Ctx) Result {
        if (comptime !@hasDecl(renderer, "save_screenshot"))
            return self.logger.print("save_screenshot not supported", .{});
        var path: []const u8 = undefined;
        if (try ctx.args.match(.{tp.extract(&path)}))
            return self.rdr_.save_screenshot(path, .quiet);
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        self.rdr_.save_screenshot(try root.default_screenshot_path(self.allocator, &path_buf), .announce);
    }
    pub const save_screenshot_meta: Meta = .{
        .description = if (@hasDecl(renderer, "save_screenshot")) "Save screenshot" else &.{},
        .arguments = &.{.string},
    };

    pub fn switch_terminals(self: *Self, ctx: Ctx) Result {
        return self.enter_overlay_mode(@import("mode/overlay/terminal_palette.zig").Type, ctx);
    }
    pub const switch_terminals_meta: Meta = .{ .description = "Switch terminals" };

    pub fn confirm(self: *Self, ctx: Ctx) Result {
        var text: []const u8 = undefined;
        var choices_cbor: []const u8 = undefined;
        var on_cancel: ?cbor.Raw = null;
        if (!(try ctx.args.match(.{ tp.extract(&text), tp.extract_cbor(&choices_cbor) }) or
            try ctx.args.match(.{ tp.extract(&text), tp.extract_cbor(&choices_cbor), tp.extract(&on_cancel) })))
            return error.InvalidConfirmArgument;
        var choices: std.ArrayList(Confirm.Choice) = .empty;
        defer choices.deinit(self.allocator);
        var len = try cbor.decodeArrayHeader(&choices_cbor);
        while (len > 0) : (len -= 1) {
            var choice: Confirm.Choice = .{ .label = "", .action = .empty };
            if (!(try cbor.matchValue(&choices_cbor, .{ cbor.extract(&choice.label), cbor.extract(&choice.action) }) or
                try cbor.matchValue(&choices_cbor, .{ cbor.extract(&choice.label), cbor.extract(&choice.action), cbor.extract(&choice.severity) }) or
                try cbor.matchValue(&choices_cbor, .{ cbor.extract(&choice.label), cbor.extract(&choice.action), cbor.extract(&choice.severity), cbor.extract(&choice.default) })))
                return error.InvalidConfirmArgument;
            (try choices.addOne(self.allocator)).* = choice;
        }
        return open_confirm(.{ .message = text, .choices = choices.items, .on_cancel = on_cancel });
    }
    pub const confirm_meta: Meta = .{ .arguments = &.{ .string, .array } };

    pub fn exit_overlay_mode(self: *Self, ctx: Ctx) Result {
        if (self.input_mode_outer_ == null) return enter_mode_default(self, ctx);
        if (self.input_mode_) |*mode| mode.deinit();
        self.input_mode_ = self.input_mode_outer_;
        self.input_mode_outer_ = null;
        if (self.keyboard_focus_outer) |widget| if (self.is_live_widget_ptr(widget))
            widget.focus();
        refresh_hover(@src());
    }
    pub const exit_overlay_mode_meta: Meta = .{};

    pub fn find(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/find.zig"), ctx);
    }
    pub const find_meta: Meta = .{ .description = "Find" };

    pub fn find_in_files(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/find_in_files.zig"), ctx);
    }
    pub const find_in_files_meta: Meta = .{ .description = "Find in files" };

    pub fn goto(self: *Self, ctx: Ctx) Result {
        var line: usize = undefined;
        var column: usize = undefined;
        return if (try ctx.args.match(.{tp.extract(&line)}))
            command.executeName("goto_line", command.fmt(.{line}))
        else if (try ctx.args.match(.{ tp.extract(&line), tp.extract(&column) }))
            command.executeName("goto_line_and_column", command.fmt(.{ line, column }))
        else
            enter_mini_mode(self, @import("mode/mini/goto.zig"), ctx);
    }
    pub const goto_meta: Meta = .{
        .description = "Go to line",
        .arguments = &.{.integer},
    };

    pub fn goto_offset(self: *Self, ctx: Ctx) Result {
        var offset: usize = undefined;
        return if (try ctx.args.match(.{tp.extract(&offset)}))
            command.executeName("goto_byte_offset", command.fmt(.{offset}))
        else
            enter_mini_mode(self, @import("mode/mini/goto_offset.zig"), ctx);
    }
    pub const goto_offset_meta: Meta = .{
        .description = "Go to byte offset",
        .arguments = &.{.integer},
    };

    pub fn toggle_goto_style(self: *Self, ctx: Ctx) Result {
        return if (self.mini_mode_) |mode|
            if (std.mem.eql(u8, mode.name, "＃goto byte"))
                command.executeName("goto", ctx)
            else
                command.executeName("goto_offset", ctx)
        else
            command.executeName("goto", ctx);
    }
    pub const toggle_goto_style_meta: Meta = .{ .description = "Toggle goto byte offset mode" };

    pub fn move_to_char(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/move_to_char.zig"), ctx);
    }
    pub const move_to_char_meta: Meta = .{ .description = "Move to character" };

    pub fn get_char_command(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/char_command.zig"), ctx);
    }
    pub const get_char_command_meta: Meta = .{ .description = "Read a character and run a command with it", .arguments = &.{ .string, .string } };

    pub fn replace(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/replace.zig"), ctx);
    }
    pub const replace_meta: Meta = .{ .description = "Replace with character" };

    pub fn underline(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/underline.zig"), ctx);
    }
    pub const underline_meta: Meta = .{ .description = "Underline with character" };

    pub fn match(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/match.zig"), ctx);
    }
    pub const match_meta: Meta = .{ .description = "Match mode" };

    pub fn goto_word(self: *Self, ctx: Ctx) Result {
        const editor = get_active_editor() orelse return;
        const labels = try editor.begin_jump_labels();
        if (labels.len == 0) {
            editor.clear_jump_labels();
            editor.logger.print("goto word: no words in view", .{});
            return;
        }
        enter_mini_mode(self, @import("mode/mini/jump.zig"), ctx) catch |e| {
            editor.clear_jump_labels();
            return e;
        };
    }
    pub const goto_word_meta: Meta = .{ .description = "Go to word (jump labels)" };

    pub fn open_file(self: *Self, ctx: Ctx) Result {
        if (get_active_selection(self.allocator)) |text| {
            defer self.allocator.free(text);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.allocator);
            const file_path = project_manager.expand_home(self.allocator, &buf, text);
            const link = try file_link.parse(file_path);
            switch (link) {
                .file => |file| return probe_file_link(file.path, file_path),
                .url => |url| return Self.open_url(url.url),
                .dir => {},
            }
        } else if (get_active_editor()) |editor| {
            if (editor.get_file_link_at_cursor(self.allocator, editor.get_primary().cursor)) |result| {
                const link, _ = result;
                defer link.deinit(self.allocator);
                switch (link) {
                    .file => |file| {
                        // keep the line and column, navigate_file_link parses this text again
                        var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
                        var writer: std.Io.Writer = .fixed(&buf);
                        file_link.write_file_link(&writer, file) catch return probe_file_link(file.path, file.path);
                        return probe_file_link(file.path, writer.buffered());
                    },
                    .url => |url| return Self.open_url(url.url),
                    .dir => return,
                }
            }
        }
        return enter_mini_mode(self, @import("mode/mini/open_file.zig"), ctx);
    }
    pub const open_file_meta: Meta = .{ .description = "Open file" };

    pub fn open_file_mini(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/open_file.zig"), ctx);
    }
    pub const open_file_mini_meta: Meta = .{};

    pub fn navigate_file_link(_: *Self, ctx: Ctx) Result {
        var link_text: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&link_text)}) catch false))
            return error.InvalidNavigateFileLinkArgument;
        const link = file_link.parse(link_text) catch return;
        const file = switch (link) {
            .file => |file| file,
            else => return file_link.navigate(tp.self_pid(), &link),
        };
        var args_buf: [tp.max_message_size]u8 = undefined;
        var navigate_ctx = ctx;
        navigate_ctx.args = .{ .buf = cbor.fmt(&args_buf, file_link.navigate_args(file)) };
        try command.executeName("navigate", navigate_ctx);
        return file_link.select(tp.self_pid(), file);
    }
    pub const navigate_file_link_meta: Meta = .{ .arguments = &.{.string} };

    pub fn open_url(self: *Self, ctx: Ctx) Result {
        var url: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&url)}) catch false))
            return error.InvalidOpenUrlArgument;
        return open_url_with_handler(self, url);
    }
    pub const open_url_meta: Meta = .{ .arguments = &.{.string} };

    pub fn open_url_at_cursor(self: *Self, _: Ctx) Result {
        const editor = get_active_editor() orelse return self.logger.print("no url at cursor", .{});
        const link, _ = editor.get_file_link_at_cursor(self.allocator, editor.get_primary().cursor) orelse
            return self.logger.print("no url at cursor", .{});
        defer link.deinit(self.allocator);
        switch (link) {
            .url => |url| return open_url_with_handler(self, url.url),
            .file, .dir => return self.logger.print("no url at cursor", .{}),
        }
    }
    pub const open_url_at_cursor_meta: Meta = .{ .description = "Open URL at cursor" };

    fn open_url_with_handler(self: *Self, url: []const u8) Result {
        const handler = self.config_.url_handler;
        if (handler.len == 0) return self.logger.print("no url_handler configured", .{});
        var arena_allocator = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_allocator.deinit();
        const arena = arena_allocator.allocator();
        const argv = try arena.alloc([]const u8, handler.len);
        for (handler, argv) |arg, *expanded|
            expanded.* = @import("expansion.zig").expand_vars(arena, arg, &.{
                .{ .name = "url", .value = url },
            }) catch |e| switch (e) {
                error.NotFound => return error.Stop,
                else => |e_| return e_,
            };
        self.logger.print("open url: {s}", .{url});
        shell.execute_detached(self.allocator, argv) catch |e| switch (e) {
            error.ExecutableNotFound => return self.logger.print_err("open_url", "'{s}' executable not found", .{argv[0]}),
            else => |e_| return e_,
        };
    }

    pub fn save_as(self: *Self, ctx: Ctx) Result {
        return enter_mini_mode(self, @import("mode/mini/save_as.zig"), ctx);
    }
    pub const save_as_meta: Meta = .{ .description = "Save as" };

    pub fn rename_file(self: *Self, ctx: Ctx) Result {
        const editor = get_active_editor() orelse return tp.exit("no file");
        const buffer = editor.buffer orelse return tp.exit("no file");
        if (buffer.is_ephemeral()) return tp.exit("not a file");
        return enter_mini_mode(self, @import("mode/mini/rename_file.zig"), ctx);
    }
    pub const rename_file_meta: Meta = .{ .description = "Rename file" };

    fn enter_mini_mode(self: *Self, comptime mode: anytype, ctx: Ctx) !void {
        const ctx_: command.Context = .empty_from(ctx);
        self.keyboard_focus_outer = self.keyboard_focus;
        clear_keyboard_focus();
        errdefer if (self.keyboard_focus_outer) |widget| if (self.is_live_widget_ptr(widget))
            widget.focus();
        if (self.mini_mode_) |_| try exit_mini_mode(self, ctx_);
        if (self.input_mode_outer_) |_| try exit_overlay_mode(self, ctx_);
        if (self.input_mode_outer_ != null) @panic("exit_overlay_mode failed");
        const input_mode_, const mini_mode_ = try mode.create(self.allocator, ctx);
        self.input_mode_outer_ = self.input_mode_;
        self.input_mode_ = input_mode_;
        self.mini_mode_ = mini_mode_;
        if (self.input_mode_) |*m| m.run_init();
    }

    pub fn exit_mini_mode(self: *Self, _: Ctx) Result {
        if (self.mini_mode_) |_| {} else return;
        if (self.input_mode_) |*mode| mode.deinit();
        self.input_mode_ = self.input_mode_outer_;
        self.input_mode_outer_ = null;
        self.mini_mode_ = null;
        if (self.keyboard_focus_outer) |widget| if (self.is_live_widget_ptr(widget))
            widget.focus();
    }
    pub const exit_mini_mode_meta: Meta = .{ .description = "Cancel" };

    pub fn open_keybind_config(self: *Self, _: Ctx) Result {
        var mode_parts = std.mem.splitScalar(u8, self.config_.input_mode, '/');
        const base = mode_parts.first();
        if (!keybind.namespace_config_exists(self.allocator, base))
            try keybind.create_inherit_namespace(self.allocator, base);
        var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file_name = try keybind.namespace_config_file_name(base, &file_name_buffer);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
        try tp.self_pid().send(.{ "cmd", "open_keybind_reference", .{base} });
        self.logger.print("restart flow to use changed key bindings", .{});
    }
    pub const open_keybind_config_meta: Meta = .{ .description = "Edit key bindings" };

    pub fn open_custom_theme(self: *Self, _: Ctx) Result {
        var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file_name = try self.get_or_create_theme_file(self.allocator, &file_name_buffer);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
        self.logger.print("restart flow to use changed theme", .{});
    }
    pub const open_custom_theme_meta: Meta = .{ .description = "Customize theme" };

    pub fn run_async(self: *Self, ctx: Ctx) Result {
        var iter = ctx.args.buf;
        var len = try cbor.decodeArrayHeader(&iter);
        if (len < 1)
            return tp.exit_error(error.InvalidRunAsyncArgument, null);

        var cmd: []const u8 = undefined;
        if (!try cbor.matchValue(&iter, cbor.extract(&cmd)))
            return tp.exit_error(error.InvalidRunAsyncArgument, null);
        len -= 1;

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        while (len > 0) : (len -= 1) {
            var arg: []const u8 = undefined;
            if (try cbor.matchValue(&iter, cbor.extract_cbor(&arg))) {
                try args.append(self.allocator, arg);
            } else return tp.exit_error(error.InvalidRunAsyncArgument, null);
        }

        var args_cb: std.Io.Writer.Allocating = .init(self.allocator);
        defer args_cb.deinit();
        {
            const writer = &args_cb.writer;
            try cbor.writeArrayHeader(writer, args.items.len);
            for (args.items) |arg| try writer.writeAll(arg);
        }

        var msg_cb: std.Io.Writer.Allocating = .init(self.allocator);
        defer msg_cb.deinit();
        {
            const writer = &msg_cb.writer;
            try cbor.writeArrayHeader(writer, 3);
            try cbor.writeValue(writer, "cmd");
            try cbor.writeValue(writer, cmd);
            try writer.writeAll(args_cb.written());
        }
        try tp.self_pid().send_raw(.{ .buf = msg_cb.written() });
    }
    pub const run_async_meta: Meta = .{};

    pub fn enter_vim_mode(_: *Self, _: Ctx) Result {
        try @import("mode/vim.zig").init();
    }
    pub const enter_vim_mode_meta: Meta = .{};

    pub fn exit_vim_mode(_: *Self, _: Ctx) Result {
        @import("mode/vim.zig").deinit();
    }
    pub const exit_vim_mode_meta: Meta = .{};

    pub fn enter_helix_mode(_: *Self, _: Ctx) Result {
        try @import("mode/helix.zig").init();
    }
    pub const enter_helix_mode_meta: Meta = .{};

    pub fn exit_helix_mode(_: *Self, _: Ctx) Result {
        @import("mode/helix.zig").deinit();
    }
    pub const exit_helix_mode_meta: Meta = .{};

    pub fn clipboard_history(_: *Self, ctx: Ctx) Result {
        return try open_overlay(@import("mode/overlay/clipboard_palette.zig").Type, ctx);
    }
    pub const clipboard_history_meta: Meta = .{ .description = "Paste from clipboard history" };

    pub fn clipboard_delete(self: *Self, ctx: Ctx) Result {
        var idx: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&idx)}))
            return error.InvalidClipboardDeleteArgument;
        self.clipboard_.remove(idx);
    }
    pub const clipboard_delete_meta: Meta = .{};

    pub fn expand_centered_view(_: *Self, _: Ctx) Result {
        const conf = config_mut();
        conf.centered_view_width = conf.centered_view_width + 2;
        conf.centered_view_min_screen_width = conf.centered_view_min_screen_width + 2;
        try save_config();
        resize();
    }
    pub const expand_centered_view_meta: Meta = .{ .description = "Expand centered view" };

    pub fn shrink_centered_view(_: *Self, _: Ctx) Result {
        const conf = config_mut();
        conf.centered_view_width = conf.centered_view_width -| 2;
        conf.centered_view_min_screen_width = conf.centered_view_min_screen_width -| 2;
        try save_config();
        resize();
    }
    pub const shrink_centered_view_meta: Meta = .{ .description = "Shrink centered view" };

    pub fn panel_next_widget_style(_: *Self, _: Ctx) Result {
        if (mainview()) |mv| if (mv.is_any_panel_view_showing()) {
            set_next_style(.panel);
            need_render(@src());
            try save_config();
            return;
        };
        set_next_style(.info_box);
        need_render(@src());
        try save_config();
        tp.self_pid().send(.{ "cmd", "hover" }) catch {};
        return;
    }
    pub const panel_next_widget_style_meta: Meta = .{ .description = "Next panel style" };

    pub fn hint_window_next_widget_style(_: *Self, _: Ctx) Result {
        set_next_style(.hint_window);
        need_render(@src());
        try save_config();
    }
    pub const hint_window_next_widget_style_meta: Meta = .{ .description = "Next hint window style" };

    pub fn dropdown_next_widget_style(_: *Self, _: Ctx) Result {
        set_next_style(.dropdown);
        need_render(@src());
        try save_config();
    }
    pub const dropdown_next_widget_style_meta: Meta = .{ .description = "Next dropdown style" };

    pub fn menu_next_widget_style(_: *Self, _: Ctx) Result {
        set_next_style(.menu);
        need_render(@src());
        try save_config();
    }
    pub const menu_next_widget_style_meta: Meta = .{ .description = "Next menu style" };

    pub fn dialog_next_widget_style(_: *Self, _: Ctx) Result {
        set_next_style(.dialog);
        need_render(@src());
        try save_config();
    }
    pub const dialog_next_widget_style_meta: Meta = .{ .description = "Next dialog style" };

    pub fn info_box_next_widget_style(_: *Self, _: Ctx) Result {
        set_next_style(.info_box);
        need_render(@src());
        try save_config();
    }
    pub const info_box_next_widget_style_meta: Meta = .{ .description = "Next info box style" };
};

pub const MiniMode = struct {
    name: []const u8,
    mini_editor: ?*MiniEditor = null,
};

pub const Mode = keybind.Mode;
pub const KeybindHints = keybind.KeybindHints;

const Instance = struct { self: ?*Self = null };

fn current() *Self {
    if (builtin.mode == .debug) context_check();
    return SessionContext.current().state(Instance).self orelse @panic("tui call out of context");
}

pub fn rdr() *renderer {
    return &current().rdr_;
}

fn send_log_entries(reply: command.Reply, entries: []const logview.Entry) command.Reply.State {
    for (entries) |entry|
        switch (reply.send(.{
            "log",
            entry.time,
            entry.level,
            entry.src,
            MainView.utf8_prefix(entry.msg, MainView.max_text_reply),
        })) {
            .live => {},
            .dead => return .dead,
        };
    return .live;
}

const TraceFollower = struct {
    reply: command.Reply,
    target: tp.piid,
};

fn actor_name(allocator: Allocator, id: tp.piid) !?[]const u8 {
    const instances = try tp.live_instances(allocator);
    defer tp.free_instances(allocator, instances);
    for (instances) |instance| if (instance.id == id) return try allocator.dupe(u8, instance.name);
    return null;
}

fn send_to_trace_followers(self: *Self, m: tp.message) void {
    var id: usize = 0;
    var direction: []const u8 = "";
    var peer_id: usize = 0;
    var peer_name: []const u8 = "";
    var msg: cbor.Raw = .empty;
    if (!(m.match(.{ "debug_tap_id", tp.extract(&id), tp.extract(&direction), tp.extract(&peer_id), tp.extract(&peer_name), tp.extract(&msg) }) catch false))
        return;
    const target: tp.piid = .fromInt(id);
    const exited = std.mem.eql(u8, direction, "exit");
    const peer: ?tp.piid = if (peer_id == 0) null else .fromInt(peer_id);
    var i: usize = 0;
    while (i < self.trace_followers.items.len) {
        const follower = self.trace_followers.items[i];
        if (follower.target != target) {
            i += 1;
            continue;
        }
        const state = if (msg.bytes.len > MainView.max_text_reply)
            follower.reply.send(.{ "trace", direction, peer, peer_name, .{ "too_large", msg.bytes.len } })
        else
            follower.reply.send(.{ "trace", direction, peer, peer_name, msg });
        if (exited or state == .dead) self.remove_trace_follower(i) else i += 1;
    }
}

fn remove_trace_follower(self: *Self, i: usize) void {
    const target = self.trace_followers.swapRemove(i).target;
    for (self.trace_followers.items) |follower| if (follower.target == target) return;
    _ = tp.untap_instance(target);
}

fn send_to_log_followers(self: *Self, new_entries: []const logview.Entry) void {
    if (new_entries.len == 0) return;
    var i: usize = 0;
    while (i < self.log_followers.items.len) {
        switch (send_log_entries(self.log_followers.items[i], new_entries)) {
            .live => i += 1,
            .dead => _ = self.log_followers.swapRemove(i),
        }
    }
}

pub fn message_filters() *MessageFilter.List {
    return &current().message_filters_;
}

pub fn input_listeners() *EventHandler.List {
    return &current().input_listeners_;
}

pub fn input_mode() ?*Mode {
    return if (current().input_mode_) |*p| p else null;
}

pub fn input_mode_outer() ?*Mode {
    return if (current().input_mode_outer_) |*p| p else null;
}

pub fn is_menu_open() bool {
    const handler = (input_mode() orelse return false).event_handler orelse return false;
    return handler.dynamic_cast(MenuPopup) != null;
}

pub fn mini_mode() ?*MiniMode {
    return if (current().mini_mode_) |*p| p else null;
}

pub fn open_overlay(mode: type, ctx: command.Context) command.Result {
    return current().enter_overlay_mode(mode, ctx);
}

pub fn open_overlay_create(mode: type, ctx: command.Context, args: anytype) command.Result {
    return current().enter_overlay_mode_create(mode, ctx, args);
}

pub const Confirm = @import("mode/overlay/confirm.zig");

pub const VcsRevert = enum { file, hunk, untracked };

pub const apply_single_file_operation = MainView.apply_single_file_operation;

const crash_dialog_message =
    \\┌─╮ ╭─╮ ╭╮╷ ╷ ╶┬╴   ╭─╮ ╭─╮ ╭╮╷ ╷ ╭─╴
    \\│ │ │ │ │││    │    ├─╯ ├─┤ │││ │ │
    \\└─╯ ╰─╯ ╵╰╯    ╵    ╵   ╵ ╵ ╵╰╯ ╵ ╰─╴
    \\
    \\Flow crashed and was restarted.
    \\
    \\We apologise for the inconvenience.
;

pub fn open_confirm(options: Confirm.Options) command.Result {
    return open_overlay_create(Confirm, .empty(), .{options}) catch |e| {
        if (options.on_cancel) |msg| tp.self_pid().send_raw(.{ .buf = msg.bytes }) catch {};
        return e;
    };
}

fn confirm_open_directory(dir_path: []const u8, tree_path: ?[]const u8) command.Result {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    var text_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "Open directory {s}", .{project_manager.abbreviate_home(&home_buf, dir_path)});
    var project_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var tree_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    var choices: [2]Confirm.Choice = undefined;
    var n: usize = 0;
    if (tree_path) |path| {
        choices[n] = .{
            .label = "Show in file tree",
            .action = .{ .bytes = cbor.fmt(&tree_buf, .{ "cmd", "open_file_tree", .{path} }) },
            .default = true,
        };
        n += 1;
    }
    choices[n] = .{
        .label = "Open as project",
        .action = .{ .bytes = cbor.fmt(&project_buf, .{ "cmd", "change_project", .{dir_path} }) },
        .default = tree_path == null,
    };
    n += 1;
    return open_confirm(.{ .message = text, .choices = choices[0..n] });
}

pub fn open_menu(menu: *const Menu, anchor: MenuPopup.Anchor, owner: ?MenuPopup.Owner) command.Result {
    const hints = if (focused_panel_mode()) |mode| mode.keybind_hints() else null;
    return open_overlay_create(MenuPopup, .empty(), .{ menu, anchor, owner, hints });
}

pub fn get_frame_time() u64 {
    return current().frame_time;
}

pub fn query_cache() *syntax.QueryCache {
    return current().query_cache_;
}

pub fn is_restore_last_cursor_position_excluded(file_path: []const u8) bool {
    const basename = std.fs.path.basename(file_path);
    for (config().restore_last_cursor_position_exclusions) |exclusion|
        if (std.mem.eql(u8, basename, exclusion)) return true;
    return false;
}

pub fn config() *const @import("config") {
    return &current().config_;
}

pub fn active_theme() *const Widget.Theme {
    return current().current_theme();
}

pub fn active_color_scheme() Widget.Theme.Type {
    return current().color_scheme;
}

pub fn get_tab_width() usize {
    const self = current();
    return self.session_tab_width orelse self.config_.tab_width;
}

pub fn highlight_columns() []const u16 {
    return current().highlight_columns_;
}

pub fn config_mut() *@import("config") {
    return &current().config_;
}

pub fn mainview() ?*MainView {
    return if (current().mainview_) |*mv| mv.dynamic_cast(MainView) else null;
}

pub fn sync_with_vcs() !void {
    try project_manager.request_sync_with_vcs();
}

pub fn mainview_widget() Widget {
    return current().mainview_ orelse @panic("tui main view not found");
}

pub fn get_active_editor() ?*@import("editor.zig").Editor {
    if (mainview()) |mv_| if (mv_.get_active_editor()) |editor|
        return editor;
    return null;
}

pub fn get_active_selection(allocator: std.mem.Allocator) ?[]u8 {
    const editor = get_active_editor() orelse return null;
    const sel = editor.get_primary().selection orelse return null;
    return editor.get_selection(sel, allocator) catch null;
}

pub fn get_buffer_manager() ?*@import("Buffer").Manager {
    return if (mainview()) |mv| &mv.buffer_manager else null;
}

fn invalidate_probe(self: *Self, m: tp.message) void {
    var path: []const u8 = undefined;
    var to_path: []const u8 = undefined;
    if (m.match(.{ "FS", "change", tp.extract(&path), tp.more }) catch false)
        return self.file_probe.invalidate(path);
    if (m.match(.{ "FS", "rename", tp.extract(&path), tp.extract(&to_path), tp.more }) catch false) {
        self.file_probe.invalidate(path);
        self.file_probe.invalidate(to_path);
    }
}

pub fn probed(file_path: []const u8) ?FileProbe.Info {
    return current().file_probe.get(root.get_io(), file_path);
}

pub fn probe(file_path: []const u8, request: FileProbe.Request) void {
    const self = current();
    const buffer_manager = get_buffer_manager() orelse return;
    self.file_probe.probe(buffer_manager, root.get_io(), file_path, request);
}

pub fn probe_async(file_path: []const u8) void {
    const self = current();
    const buffer_manager = get_buffer_manager() orelse return;
    self.file_probe.probe_async(buffer_manager, root.get_io(), file_path);
}

pub fn open_url(url: []const u8) void {
    tp.self_pid().send(.{ "cmd", "open_url", .{url} }) catch |e| std.log.err("send open_url failed: {t}", .{e});
}

fn probe_file_link(file_path: []const u8, link_text: []const u8) void {
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    probe(file_path, .{
        .file = .{ .bytes = cbor.fmt(&buf, .{ "cmd", "navigate_file_link", .{link_text} }) },
        .other = .{ .bytes = tp.message.fmt(.{ "cmd", "open_file_mini" }).buf },
    });
}

pub const LinkState = enum { unknown, text_file, other };

pub fn probe_link(file_path: []const u8) LinkState {
    const info = probed(file_path) orelse {
        probe_async(file_path);
        return .unknown;
    };
    return if (info.is_text_file()) .text_file else .other;
}

pub fn clear_probe_cache() void {
    current().file_probe.clear();
}

pub fn probe_all(paths: []const []const u8, then: ?cbor.Raw) void {
    const self = current();
    const buffer_manager = get_buffer_manager() orelse return;
    self.file_probe.probe_all(buffer_manager, root.get_io(), paths, then);
}

fn context_check() void {
    if (builtin.mode == .debug) {
        const tui_proc = tp.env.get().proc("tui");
        if (tui_proc.expired())
            @panic("tui call out of context (expired)");
        const tui_proc_id = tui_proc.instance_id();
        const self_proc_id = tp.self_pid().instance_id();
        if (tui_proc_id != self_proc_id)
            std.debug.panic("tui call out of context (piid wrong: tui {f} != {f})", .{ tui_proc_id, self_proc_id });
    }
    if (!SessionContext.is_current()) @panic("tui call out of context");
}

pub fn get_mode() []const u8 {
    return if (current().mini_mode_) |m|
        m.name
    else if (current().input_mode_) |m|
        m.name
    else
        "INI";
}

pub fn is_interesting_selection(unit: []const u8, size: usize) bool {
    if (!std.mem.eql(u8, unit, "chars")) return true;
    const mode = if (get_keybind_mode()) |mode| mode.min_selection_chars orelse 0 else 0;
    return size >= @max(config().min_selection_chars, mode);
}

pub fn get_keybind_mode() ?Mode {
    const self = current();
    return self.input_mode_ orelse self.delayed_init_input_mode;
}

pub fn update_drag_source(drag_source: Widget, btn: MouseEvent.Button) void {
    const self = current();
    self.drag_source = drag_source;
    self.drag_button = btn;
}

fn set_drag_source(self: *Self, drag_source: ?Widget, btn: MouseEvent.Button) void {
    self.drag_source = drag_source;
    self.drag_button = btn;
}

pub fn capture_hover(btn: MouseEvent.Button) void {
    current().hover_capture = btn;
}

pub fn get_drag_source() struct { ?Widget, MouseEvent.Button } {
    const self = current();
    return .{ self.drag_source, self.drag_button };
}

pub fn get_drag_press_coord() ?MouseEvent.Coord {
    const press = current().drag_press orelse return null;
    return press.coord;
}

pub fn reset_drag_context() void {
    const self = current();
    self.drag_source = null;
    self.drag_button = .none;
}

fn maybe_reset_drag_source(self: *Self, btn: MouseEvent.Button) void {
    if (self.drag_button != btn) return;
    self.drag_source = null;
    self.drag_button = .none;
}

pub const RenderBlock = enum(usize) { _ };

pub fn block_render(timeout_ms: u64, name: []const u8) RenderBlock {
    return block_render_with(timeout_ms, name, "render_block_timeout");
}

/// a render block that is expected to expire without an error
pub fn block_render_expiring(timeout_ms: u64, name: []const u8) RenderBlock {
    return block_render_with(timeout_ms, name, "render_block_expired");
}

fn block_render_with(timeout_ms: u64, name: []const u8, timeout_msg: []const u8) RenderBlock {
    const self = current();
    const id = self.next_render_block;
    self.next_render_block += 1;
    var timeout = tp.timeout.init_ms(timeout_ms, tp.message.fmt(.{ timeout_msg, id, name })) catch |e| {
        self.logger.err("render", e);
        return @fromBackingInt(@intCast(0));
    };
    self.render_blocks.put(self.allocator, id, timeout) catch |e| {
        timeout.cancel() catch {};
        timeout.deinit();
        self.logger.err("render", e);
        return @fromBackingInt(@intCast(0));
    };
    return @fromBackingInt(@intCast(id));
}

pub fn unblock_render(block: RenderBlock) void {
    const self = current();
    var kv = self.render_blocks.fetchRemove(@backingInt(block)) orelse return;
    kv.value.cancel() catch {};
    kv.value.deinit();
    if (self.render_blocks.count() > 0 or !self.render_skipped) return;
    self.render_skipped = false;
    need_render(@src());
}

pub fn is_render_blocked() bool {
    return current().render_blocks.count() > 0;
}

pub fn need_render(src: std.builtin.SourceLocation) void {
    const self = current();
    if (!(self.render_pending or self.frame_clock_running)) {
        tp.trace(tp.channel.debug, .{ "tui", "need_render", src.fn_name, src.file, src.line });
        self.render_pending = true;
        tp.self_pid().send(.{"render"}) catch {};
    }
}

pub fn frames_rendered() usize {
    const self = current();
    return self.frames_rendered_;
}

pub fn resize() void {
    const self = current();
    const scr = screen();
    const half_scr = (scr.h -| 2) / 2;
    Buffer.View.scroll_cursor_min_border_distance = @min(half_scr, self.config_.scroll_cursor_min_border_distance);
    mainview_widget().resize(scr);
    refresh_hover(@src());
    need_render(@src());
}

pub fn post_on_ui_ready(m: anytype) void {
    current().on_ui_ready.post(m) catch {};
}

pub fn plane() renderer.Plane {
    return current().rdr_.stdplane();
}

fn stdplane(self: *Self) renderer.Plane {
    return self.rdr_.stdplane();
}

pub fn submit_layer(target: renderer.Layer.Target) renderer.Layer.Handle {
    return current().rdr_.submit_layer(target);
}

pub const TopLayerMode = enum {
    /// Frosted-glass overlay.
    overlay,
    /// Solid UI element.
    solid,
};

pub fn top_layer(box: @import("Box.zig"), xoffset: i32, yoffset: i32, mode: TopLayerMode) ?renderer.Plane {
    const self = current();
    if (self.top_layer_) |_| return null;
    const id = self.top_layer_id_ orelse blk: {
        const new_id = renderer.Layer.next_id();
        self.top_layer_id_ = new_id;
        break :blk new_id;
    };
    self.top_layer_ = renderer.Layer.init(self.allocator, .{
        .h = @intCast(box.h),
        .w = @intCast(box.w),
        .id = id,
    }) catch @panic("OOM toplayer");
    self.top_layer_.?.z_index = .top;
    self.top_layer_.?.transparent_bg = mode == .solid;
    self.top_layer_handle = self.rdr_.submit_layer(.{
        .src = self.top_layer_.?,
        .dst = self.rdr_.stdplane().window,
        .y = @intCast(box.y),
        .x = @intCast(box.x),
        .yoffset = @intCast(yoffset),
        .xoffset = @intCast(xoffset),
        .alpha = switch (mode) {
            .overlay => self.palette_opacity_(),
            .solid => 0xFF,
        },
        .z_index = .top,
        .blend = switch (mode) {
            .overlay => .src_over_blur,
            .solid => .src_over,
        },
    });
    return self.top_layer_.?.plane();
}

fn palette_opacity_(self: *Self) u8 {
    const alpha = std.math.clamp(self.config_.palette_opacity * 255, 0, 255);
    return @intFromFloat(alpha);
}

pub fn palette_opacity() u8 {
    return current().palette_opacity_();
}

pub fn have_top_layer() bool {
    const self = current();
    return self.top_layer_ != null;
}

fn top_layer_reset(self: *Self) void {
    if (self.top_layer_) |top_layer_| {
        top_layer_.deinit();
        self.top_layer_ = null;
        self.top_layer_handle = null;
    }
}

pub fn egc_chunk_width(chunk: []const u8, abs_col: usize, tab_width: usize) usize {
    return plane().egc_chunk_width(chunk, abs_col, tab_width);
}

pub fn egc_chunk_col_pos(chunk: []const u8, abs_col: usize, tab_width: usize, col: usize) usize {
    return plane().egc_chunk_col_pos(chunk, abs_col, tab_width, col);
}

pub fn egc_last(egcs: []const u8) []const u8 {
    return renderer.Plane.egc_last(egcs);
}

pub fn mouse_cell() ?MouseEvent.Cell {
    const coord = current().last_hover orelse return null;
    const root_plane = plane();
    return coord.to_cell(.{ .cell_width = root_plane.cell_x(), .cell_height = root_plane.cell_y() });
}

pub fn screen() Widget.Box {
    const root_plane = plane();
    var box = Widget.Box.from(root_plane);
    const root_screen = root_plane.window.screen;
    const cw: u32 = root_plane.cell_x();
    const ch: u32 = root_plane.cell_y();
    const used_w: u32 = @as(u32, root_screen.width) * cw;
    const used_h: u32 = @as(u32, root_screen.height) * ch;
    if (root_screen.width_pix > used_w and root_screen.width_pix - used_w < cw)
        box.extra_x = @intCast(root_screen.width_pix - used_w);
    if (root_screen.height_pix > used_h and root_screen.height_pix - used_h < ch)
        box.extra_y = @intCast(root_screen.height_pix - used_h);
    return box;
}

pub fn window_frame() renderer.Layer.Frame {
    const root_plane = plane();
    const root_screen = root_plane.window.screen;
    const w: i32 = if (root_screen.width_pix > 0) root_screen.width_pix else @as(i32, root_screen.width) * root_plane.cell_x();
    const h: i32 = if (root_screen.height_pix > 0) root_screen.height_pix else @as(i32, root_screen.height) * root_plane.cell_y();
    return .{ .x = 0, .y = 0, .w = w, .h = h };
}

pub fn fontface() []const u8 {
    return current().fontface_;
}

pub fn fontfaces(allocator: std.mem.Allocator) error{OutOfMemory}![][]const u8 {
    return current().fontfaces_.toOwnedSlice(allocator);
}

pub fn theme() *const Widget.Theme {
    return current().current_theme();
}

pub fn find_scope_style(theme_: *const Widget.Theme, scope: []const u8) ?Widget.Theme.Token {
    if (theme_.scope_type != .text_mate) return scope_to_theme_token(theme_, scope);
    return if (find_scope_fallback(scope)) |tm_scope|
        scope_to_theme_token(theme_, tm_scope) orelse
            scope_to_theme_token(theme_, scope)
    else
        scope_to_theme_token(theme_, scope);
}

fn scope_to_theme_token(theme_: *const Widget.Theme, document_scope: []const u8) ?Widget.Theme.Token {
    if (theme_.tokens.len == 0) return null;
    var idx = theme_.tokens.len - 1;
    var matched: ?Widget.Theme.Token = null;
    var done = false;
    while (!done) : (if (idx == 0) {
        done = true;
    } else {
        idx -= 1;
    }) {
        const token = theme_.tokens[idx];
        const theme_scope = Widget.scopes[token.id];
        const last_matched_scope = if (matched) |tok| Widget.scopes[tok.id] else "";
        if (theme_scope.len < last_matched_scope.len) continue;
        if (theme_scope.len < document_scope.len and document_scope[theme_scope.len] != '.') continue;
        if (theme_scope.len > document_scope.len) continue;
        const prefix = @min(theme_scope.len, document_scope.len);
        if (std.mem.eql(u8, theme_scope[0..prefix], document_scope[0..prefix]))
            matched = token;
    }
    return matched;
}

fn find_scope_fallback(scope: []const u8) ?[]const u8 {
    for (fallbacks) |fallback| {
        if (fallback.ts.len > scope.len)
            continue;
        if (std.mem.eql(u8, fallback.ts, scope[0..fallback.ts.len]))
            return fallback.tm;
    }
    return null;
}

pub const FallBack = struct { ts: []const u8, tm: []const u8 };
pub const fallbacks: []const FallBack = &[_]FallBack{
    .{ .ts = "namespace", .tm = "entity.name.namespace" },
    .{ .ts = "type.builtin", .tm = "keyword.type" },
    .{ .ts = "type.defaultLibrary", .tm = "support.type" },
    .{ .ts = "type", .tm = "entity.name.type" },
    .{ .ts = "struct", .tm = "storage.type.struct" },
    .{ .ts = "class.defaultLibrary", .tm = "support.class" },
    .{ .ts = "class", .tm = "entity.name.type.class" },
    .{ .ts = "interface", .tm = "entity.name.type.interface" },
    .{ .ts = "enumMember", .tm = "variable.other.enummember" },
    .{ .ts = "enum", .tm = "entity.name.type.enum" },
    .{ .ts = "constant.builtin", .tm = "keyword.constant" },
    .{ .ts = "constant", .tm = "entity.name.constant" },
    .{ .ts = "function.defaultLibrary", .tm = "support.function" },
    .{ .ts = "function.builtin", .tm = "entity.name.function" },
    .{ .ts = "function.call", .tm = "entity.name.function.function-call" },
    .{ .ts = "function", .tm = "entity.name.function" },
    .{ .ts = "method", .tm = "entity.name.function.member" },
    .{ .ts = "macro", .tm = "entity.name.function.macro" },
    .{ .ts = "variable.readonly.defaultLibrary", .tm = "support.constant" },
    .{ .ts = "variable.readonly", .tm = "variable.other.constant" },
    .{ .ts = "variable.member", .tm = "property" },
    // .{ .ts = "variable.parameter", .tm = "variable" },
    // .{ .ts = "variable", .tm = "entity.name.variable" },
    .{ .ts = "label", .tm = "entity.name.label" },
    .{ .ts = "parameter", .tm = "variable.parameter" },
    .{ .ts = "property.readonly", .tm = "variable.other.constant.property" },
    .{ .ts = "property", .tm = "variable.other.property" },
    .{ .ts = "event", .tm = "variable.other.event" },
    .{ .ts = "attribute", .tm = "keyword" },
    .{ .ts = "number", .tm = "constant.numeric" },
    .{ .ts = "operator", .tm = "keyword.operator" },
    .{ .ts = "boolean", .tm = "keyword.constant.bool" },
    .{ .ts = "string", .tm = "string.quoted.double" },
    .{ .ts = "character", .tm = "string.quoted.single" },
    .{ .ts = "field", .tm = "variable" },
    .{ .ts = "repeat", .tm = "keyword.control.repeat" },
    .{ .ts = "keyword.conditional", .tm = "keyword.control.conditional" },
    .{ .ts = "keyword.repeat", .tm = "keyword.control.repeat" },
    .{ .ts = "keyword.modifier", .tm = "keyword.storage" },
    .{ .ts = "keyword.type", .tm = "keyword.structure" },
    .{ .ts = "keyword.function", .tm = "storage.type.function" },
    .{ .ts = "text.title", .tm = "entity.name.section" },
    .{ .ts = "text.strong", .tm = "markup.bold" },
    .{ .ts = "text.emphasis", .tm = "markup.italic" },
    .{ .ts = "diff.minus", .tm = "markup.deleted.diff" },
    .{ .ts = "diff.plus", .tm = "markup.inserted.diff" },
};

fn set_terminal_style(self: *Self, theme_: *const Widget.Theme) void {
    self.rdr_.set_terminal_cursor_color(theme_.editor_cursor.bg.?);
    self.rdr_.set_terminal_secondary_cursor_color(theme_.editor_cursor_secondary.bg orelse theme_.editor_cursor.bg.?);
    if (build_options.gui or self.config_.enable_terminal_color_scheme)
        self.rdr_.set_terminal_style(theme_.editor);
    self.rdr_.set_color_scheme(theme_.type);
}

pub fn get_cursor_shape() renderer.CursorShape {
    const self = current();
    const default_cursor = self.config_.default_cursor;
    const shape_ = if (self.config_.modes_can_change_cursor)
        if (self.input_mode_) |mode|
            mode.cursor_shape orelse default_cursor
        else
            default_cursor
    else
        default_cursor;
    const shape = if (self.rdr_.vx.caps.multi_cursor and shape_ == .default)
        .beam_blink
    else
        shape_;
    return switch (shape) {
        .default => .default,
        .block_blink => .block_blink,
        .block => .block,
        .underline_blink => .underline_blink,
        .underline => .underline,
        .beam_blink => .beam_blink,
        .beam => .beam,
    };
}

pub fn is_cursor_beam() bool {
    return switch (get_cursor_shape()) {
        .beam, .beam_blink => true,
        else => false,
    };
}

pub fn get_mouse_commands() keybind.MouseCommands {
    const self = current();
    if (self.input_mode_outer_) |*mode| return mode.mouse;
    if (self.input_mode_) |*mode| return mode.mouse;
    return .{};
}

pub fn get_focus_selection_command() ?[]const u8 {
    const self = current();
    if (self.input_mode_outer_) |*mode| return mode.focus_selection;
    if (self.input_mode_) |*mode| return mode.focus_selection;
    return null;
}

pub fn message(comptime fmt: anytype, args: anytype) void {
    var buf: [256]u8 = undefined;
    tp.self_pid().send(.{ "message", std.fmt.bufPrint(&buf, fmt, args) catch @panic("too large") }) catch {};
}

const dirty_indicator = "";
const hidden_indicator = "-";
const changed_on_disk_indicator = "󰳻";
const deleted_on_disk_indicator = "󱂥";

pub fn get_file_state_indicator(buffer_manager: *const @import("Buffer").Manager, file_name: []const u8) []const u8 {
    return if (buffer_manager.get_buffer_for_file(file_name)) |buffer| get_buffer_state_indicator(buffer) else "";
}

pub fn get_buffer_state_indicator(buffer: *const @import("Buffer")) []const u8 {
    return switch (buffer.file_state) {
        .changed_on_disk => changed_on_disk_indicator,
        .deleted_on_disk => deleted_on_disk_indicator,
        .in_sync => if (buffer.is_dirty()) dirty_indicator else if (buffer.is_hidden()) hidden_indicator else "",
    };
}

pub fn render_file_icon_color(self: *renderer.Plane, icon: []const u8, color: Widget.Theme.Color) usize {
    if (!config().show_fileicons) return 0;
    var cell = self.cell_init();
    _ = self.at_cursor_cell(&cell) catch return;
    if (!(color.color == 0xFFFFFF or color.color == 0x000000 or color.color == 0x000001)) {
        cell.set_style_fg(.{ .fg = color });
    }
    _ = self.cell_load(&cell, icon) catch {};
    _ = self.putc(&cell) catch {};
    self.cursor_move_rel(0, 1) catch {};
    _ = self.print(" ", .{}) catch {};
    return 3;
}

pub fn render_file_icon(self: *renderer.Plane, icon: []const u8, color: u24) usize {
    return render_file_icon_color(self, icon, .{ .color = color });
}

pub fn render_match_cell(self: *renderer.Plane, y: usize, x: usize, theme_: *const Widget.Theme) !void {
    self.cursor_move_yx(@intCast(y), @intCast(x));
    var cell = self.cell_init();
    _ = self.at_cursor_cell(&cell) catch return;
    cell.set_style(theme_.editor_match);
    _ = self.putc(&cell) catch {};
}

pub fn render_pointer(self: *renderer.Plane, selected: bool) void {
    const pointer = if (selected) "⏵ " else "  ";
    _ = self.print("{s}", .{pointer}) catch {};
}

fn render_file_item(
    self: *renderer.Plane,
    file_path_: []const u8,
    icon: []const u8,
    color: u24,
    indicator: []const u8,
    matches_cbor: cbor.Raw,
    active: bool,
    selected: bool,
    hover: bool,
    theme_: *const Widget.Theme,
) bool {
    const style_base = theme_.editor_widget;
    const style_label = if (active) theme_.editor_cursor else if (hover or selected) theme_.editor_selection else theme_.editor_widget;
    const style_hint = if (find_scope_style(theme_, "entity.name")) |sty| sty.style else style_label;
    self.set_base_style(style_base);
    self.erase();
    self.home();
    self.set_style(style_label);
    if (active or hover or selected) {
        self.fill(" ");
        self.home();
    }

    self.set_style(style_hint);
    render_pointer(self, selected);

    const icon_width = render_file_icon(self, icon, color);

    self.set_style(style_label);
    _ = self.print("{s} ", .{file_path_}) catch {};

    self.set_style(style_hint);
    _ = self.print_aligned_right(0, "{s}\u{00A0}", .{indicator}) catch {};

    var iter = matches_cbor.bytes;
    var index: usize = 0;
    var len = cbor.decodeArrayHeader(&iter) catch return false;
    while (len > 0) : (len -= 1) {
        if (cbor.matchValue(&iter, cbor.extract(&index)) catch break) {
            render_match_cell(self, 0, index + 2 + icon_width, theme_) catch break;
        } else break;
    }
    return false;
}

pub fn render_file_item_cbor(self: *renderer.Plane, file_item_cbor: cbor.Raw, active: bool, selected: bool, hover: bool, theme_: *const Widget.Theme) bool {
    var iter = file_item_cbor.bytes;
    var file_path_: []const u8 = undefined;
    var icon: []const u8 = undefined;
    var color: u24 = undefined;
    var indicator: []const u8 = undefined;
    var matches_cbor: cbor.Raw = .empty;

    if (!(cbor.matchString(&iter, &file_path_) catch false)) @panic("invalid buffer file path");
    if (!(cbor.matchString(&iter, &icon) catch false)) @panic("invalid buffer file type icon");
    if (!(cbor.matchInt(u24, &iter, &color) catch false)) @panic("invalid buffer file type color");
    if (!(cbor.matchString(&iter, &indicator) catch false)) indicator = "";

    if (!(cbor.matchValue(&iter, cbor.extract(&matches_cbor)) catch false)) @panic("invalid matches cbor");
    return render_file_item(self, file_path_, icon, color, indicator, matches_cbor, active, selected, hover, theme_);
}

pub fn render_symbol_color(
    self: *renderer.Plane,
    indent: u8,
    symbol: []const u8,
    icon: []const u8,
    color: Widget.Theme.Color,
    detail: []const u8,
    description: []const u8,
    matches_cbor: cbor.Raw,
    active: bool,
    selected: bool,
    hover: bool,
    theme_: *const Widget.Theme,
    detail_suffix: []const u8,
    description_suffix: []const u8,
    detail_prefix: []const u8,
    tag: []const u8,
    tag_cols: usize,
) bool {
    const style_base = theme_.editor_widget;
    const style_symbol = if (active) theme_.editor_cursor else if (hover or selected) theme_.editor_selection else theme_.editor_widget;
    const style_detail: Widget.Theme.Style = .{ .bg = style_symbol.bg, .fg = theme_.input_placeholder.fg, .fs = theme_.input_placeholder.fs };
    const style_description = if (find_scope_style(theme_, "entity.name")) |sty| sty.style else style_detail;
    self.set_base_style(style_base);
    self.erase();
    self.home();
    self.set_style(style_symbol);
    if (active or hover or selected) {
        self.fill(" ");
        self.home();
    }

    self.set_style(style_description);
    render_pointer(self, selected);

    const icon_width = render_file_icon_color(self, icon, color);

    self.set_style(style_symbol);

    for (0..indent) |_| _ = self.print(" ", .{}) catch {};

    _ = self.print("{s}", .{symbol}) catch {};

    self.set_style(style_detail);
    _ = self.print("{s}{s}{s}", .{ detail_prefix, detail, detail_suffix }) catch {};

    const blanks: [16]u8 = @splat(' ');
    const tag_area = blanks[0..if (tag_cols > 0) @min(tag_cols + 1, blanks.len) else 0];
    var lines = std.mem.splitScalar(u8, description, '\n');
    if (lines.next()) |desc| {
        self.set_style(style_description);
        _ = self.print_right(" {s}{s} {s}", .{ desc, description_suffix, tag_area }) catch {};
    }
    if (tag_cols > 0) {
        self.set_style(style_detail);
        _ = self.print_aligned_right(0, "{s}\u{00A0}", .{tag}) catch {};
    }

    var iter = matches_cbor.bytes;
    var index: usize = 0;
    var len = cbor.decodeArrayHeader(&iter) catch return false;
    while (len > 0) : (len -= 1) {
        if (cbor.matchValue(&iter, cbor.extract(&index)) catch break) {
            const col = egc_chunk_width(symbol[0..@min(symbol.len, index)], 0, 1);
            render_match_cell(self, 0, col + 2 + icon_width + indent, theme_) catch break;
        } else break;
    }
    return false;
}

pub fn render_symbol(
    self: *renderer.Plane,
    indent: u8,
    symbol: []const u8,
    icon: []const u8,
    color: u24,
    detail: []const u8,
    description: []const u8,
    matches_cbor: cbor.Raw,
    active: bool,
    selected: bool,
    hover: bool,
    theme_: *const Widget.Theme,
    detail_suffix: []const u8,
    description_suffix: []const u8,
    detail_prefix: []const u8,
    tag: []const u8,
    tag_cols: usize,
) bool {
    return render_symbol_color(
        self,
        indent,
        symbol,
        icon,
        .{ .color = color },
        detail,
        description,
        matches_cbor,
        active,
        selected,
        hover,
        theme_,
        detail_suffix,
        description_suffix,
        detail_prefix,
        tag,
        tag_cols,
    );
}

fn get_or_create_theme_file(self: *Self, allocator: std.mem.Allocator, buffer: []u8) ![]const u8 {
    const theme_name = self.current_theme().name;
    if (root.read_theme(allocator, theme_name)) |content| {
        allocator.free(content);
    } else {
        const json = try Widget.CustomTheme.jsonFromTheme(allocator, self.current_theme().*, Widget.scopes);
        defer allocator.free(json);
        try root.write_theme(theme_name, json);
    }
    return try root.get_theme_file_name(theme_name, buffer);
}

pub const WidgetType = @import("config").WidgetType;
pub const ConfigWidgetStyle = @import("config").WidgetStyle;
pub const WidgetStyle = @import("WidgetStyle.zig");
pub const WidgetLayerBox = @import("WidgetLayerBox.zig");
pub const WidgetScrollBox = @import("WidgetScrollBox.zig");

pub fn get_widget_style(widget_type: WidgetType) *const WidgetStyle {
    const config_ = config();
    return switch (widget_type) {
        .none => WidgetStyle.from_tag(config_.widget_style),
        .palette => WidgetStyle.from_tag(config_.palette_style),
        .dropdown => WidgetStyle.from_tag(config_.dropdown_style),
        .menu => WidgetStyle.from_tag(config_.menu_style),
        .panel => WidgetStyle.from_tag(config_.panel_style),
        .home => WidgetStyle.from_tag(config_.home_style),
        .pane_left => WidgetStyle.from_tag(config_.pane_left_style),
        .pane_right => WidgetStyle.from_tag(config_.pane_right_style),
        .hint_window => WidgetStyle.from_tag(config_.hint_window_style),
        .info_box => WidgetStyle.from_tag(config_.info_box_style),
        .dialog => WidgetStyle.from_tag(config_.dialog_style),
    };
}

pub fn set_next_style(widget_type: WidgetType) void {
    const ref = widget_type_config_variable(widget_type);
    ref.* = next_widget_style(ref.*);
    const self = current();
    self.logger.print("{t} style {t}", .{ widget_type, ref.* });
    resize();
}

fn next_widget_style(tag: ConfigWidgetStyle) ConfigWidgetStyle {
    const max_tag = comptime std.meta.tags(ConfigWidgetStyle).len;
    const value: usize = @backingInt(tag);
    const new_value = value + 1;
    return if (new_value >= max_tag) @fromBackingInt(@intCast(0)) else @fromBackingInt(@intCast(new_value));
}

fn widget_type_config_variable(widget_type: WidgetType) *ConfigWidgetStyle {
    const config_ = config_mut();
    return switch (widget_type) {
        .none => &config_.widget_style,
        .palette => &config_.palette_style,
        .dropdown => &config_.dropdown_style,
        .menu => &config_.menu_style,
        .panel => &config_.panel_style,
        .home => &config_.home_style,
        .pane_left => &config_.pane_left_style,
        .pane_right => &config_.pane_right_style,
        .hint_window => &config_.hint_window_style,
        .info_box => &config_.info_box_style,
        .dialog => &config_.dialog_style,
    };
}

pub fn clipboard() *Clipboard {
    const self = current();
    return &self.clipboard_;
}

pub fn clipboard_send_to_system() error{ Stop, WriteFailed, OutOfMemory }!void {
    const self = current();
    const text = try self.clipboard_.system_clipboard_text(self.allocator);
    defer self.allocator.free(text);
    return self.clipboard_send_to_system_internal(text);
}

fn clipboard_send_to_system_internal(self: *Self, text: []const u8) void {
    if (text.len > 0) {
        if (text.len > 100)
            self.logger.print("copy:{f}...", .{std.ascii.hexEscape(text[0..100], .lower)})
        else
            self.logger.print("copy:{f}", .{std.ascii.hexEscape(text, .lower)});
    }
    if (builtin.os.tag == .windows and @hasDecl(renderer, "copy_to_windows_clipboard")) {
        renderer.copy_to_windows_clipboard(text) catch |e|
            self.logger.print_err("clipboard", "failed to set clipboard: {any}", .{e});
    } else {
        self.rdr_.copy_to_system_clipboard(text);
    }
}

pub fn primary_is_clipboard() bool {
    return switch (builtin.os.tag) {
        .windows, .macos => !(build_options.gui and config().emulate_primary_selection),
        else => false,
    };
}

pub fn primary_send_to_system(text: []const u8) void {
    if (!build_options.gui and !config().enable_osc52_primary_selection) return;
    if (build_options.gui and primary_is_clipboard()) return;
    current().rdr_.copy_to_primary_selection(text);
}

pub fn set_last_palette(type_: PaletteType, ctx: command.Context) void {
    const self = current();
    if (self.last_palette) |old| {
        self.allocator.free(old.ctx.args.buf);
        self.last_palette = null;
    }
    self.last_palette = .{
        .type_ = type_,
        .ctx = .{ .io = ctx.io, .now = ctx.now, .args = ctx.args.clone(self.allocator) catch return },
    };
}

pub fn enable_match_events() void {
    keybind.set_match_events(true);
}

pub fn disable_match_events() void {
    keybind.set_match_events(false);
}

pub fn scroll_animation_timing() @import("ScrollAnimation.zig").Timing {
    return scroll_animation_timing_at(root.get_now());
}

pub fn scroll_animation_timing_at(now: std.Io.Timestamp) @import("ScrollAnimation.zig").Timing {
    const conf = config();
    return .{
        .now_us = now.toMicroseconds(),
        .min_lag_ms = conf.animation_min_lag,
        .max_lag_ms = conf.animation_max_lag,
        .curve = conf.scroll_animation_curve,
    };
}

pub fn scroll_delta_scale() f32 {
    if (comptime @hasDecl(renderer, "display_scale")) return rdr().display_scale();
    return 1;
}

pub fn scroll_cell_size() renderer.Layer.CellSize {
    const whole: renderer.Layer.CellSize = .{ .w = 1, .h = 1 };
    if (!build_options.gui or config().scroll_motion == .cells) return whole;
    const size = rdr().cell_size() orelse return whole;
    return .{ .w = @max(1, size.w), .h = @max(1, size.h) };
}

pub const MouseActions = struct {
    jump: bool = false,
    hover: bool = false,
    alt_click: bool = false,
    fast_scroll: bool = false,
    alt_scroll: bool = false,
};

pub fn mouse_actions(mods: MouseEvent.Modifiers) MouseActions {
    const conf = config();
    return .{
        .jump = mods.has(conf.mouse_click_jump),
        .hover = switch (conf.mouse_hover) {
            .always => true,
            inline else => |m| mods.has(@field(@import("config").MouseModifier, @tagName(m))),
        },
        .alt_click = mods.has(conf.mouse_click_alternate),
        .fast_scroll = mods.has(conf.mouse_scroll_fast),
        .alt_scroll = mods.has(conf.mouse_scroll_alternate),
    };
}

pub fn write_state(writer: *std.Io.Writer) error{WriteFailed}!void {
    const self = current();
    try cbor.writeArrayHeader(writer, 2);
    try cbor.writeValue(writer, self.color_scheme);
    try cbor.writeValue(writer, self.color_scheme_locked);
}

pub const RestoreColorScheme = enum { restore, skip };

pub fn extract_state(iter: *[]const u8, restore: RestoreColorScheme) (error{MatchTuiStateFailed} || cbor.Error)!void {
    const self = current();
    var color_scheme: Widget.Theme.Type = undefined;
    var color_scheme_locked: bool = undefined;
    if (!try cbor.matchValue(iter, .{
        cbor.extract(&color_scheme),
        cbor.extract(&color_scheme_locked),
    })) return error.MatchTuiStateFailed;
    if (restore == .skip) return;
    self.color_scheme = color_scheme;
    self.color_scheme_locked = color_scheme_locked;
}

pub fn terminal_has_focus() bool {
    const self = current();
    return self.terminal_focus;
}
