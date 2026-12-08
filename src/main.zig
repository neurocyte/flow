const std = @import("std");
const tui = @import("tui");
const cbor = @import("cbor");
const thespian = @import("thespian");
const color = @import("color");
const flags = @import("flags");
const zeit = @import("zeit");
const builtin = @import("builtin");
const bin_path = @import("bin_path");
const sep = std.fs.path.sep;

const list_languages = @import("list_languages.zig");
const ScriptExecutor = @import("ScriptExecutor.zig");
const StdinReader = @import("StdinReader.zig");
const macos_login_environment = @import("macos_login_environment.zig");
const file_link = @import("file_link");

const c = @import("c");

const build_options = @import("build_options");
const log = @import("log");
const RcClient = @import("RcClient");

pub const version = @embedFile("version");
pub const version_info = @embedFile("version_info");
pub const version_number: []const u8 = if (version.len > 0 and version[0] == 'v') version[1..] else version;

pub const max_diff_lines: usize = 250000;

pub const application_name = "flow";
pub const application_title = "Flow Control";
pub const application_subtext = "a programmer's text editor";
pub const application_description = application_title ++ ": " ++ application_subtext;
pub const application_variable_prefix = "FLOW";
pub const application_domain_prefix = "DEV_FLOW_CONTROL";

pub const std_options: std.Options = .{
    .log_level = if (builtin.mode == .debug) .debug else .info,
    .log_scope_levels = if (builtin.mode == .debug) &.{.{ .scope = .vaxis, .level = .info }} else &.{},
    .logFn = log.std_log_function,
};

const crash = @import("crash");
const renderer = @import("renderer");

pub const panic = crash.panic;

pub const debug = struct {
    pub const handleSegfault = crash.handle_segfault;
};

pub fn main(init: std.process.Init) anyerror!u8 {
    global_init = init;
    have_global_init = true;
    const io = init.io;
    const a = init.gpa;

    _ = attach_parent_console();

    if (builtin.os.tag == .macos) macos_desktop_launch();
    init_export_long_form_names();

    if (builtin.os.tag == .linux) {
        // drain stdin so we don't pickup junk from previous application/shell
        _ = std.os.linux.syscall3(.ioctl, @as(usize, @bitCast(@as(isize, std.posix.STDIN_FILENO))), std.os.linux.T.CFLSH, 0);
    }

    const Flags = struct {
        pub const description =
            application_title ++ ": " ++ application_subtext ++
            \\
            \\
            \\Pass in file names to be opened with an optional :LINE or :LINE:COL appended to the
            \\file name to specify a specific location, or pass +<LINE> separately to set the line.
            ;

        pub const descriptions = .{
            .project = "Set project directory (default: cwd)",
            .dir = "Set project directory (same as --project)",
            .no_persist = "Do not persist new projects",
            .frame_rate = "Set target frame rate (default: 60)",
            .debug_wait = "Wait for key press before starting UI",
            .debug_dump_on_error = "Dump stack traces on errors",
            .debug_socket = "Enable debug console on a unix socket",
            .server = "Remote control socket: absolute path, name in the default directory or 'disable'",
            .connect = "Remote control socket to connect to: absolute path, name or 'disable' (overrides " ++ FlowEnv.SOCKET.names().short ++ ")",
            .no_connect = "Do not connect to a remote instance (same as --connect disable)",
            .wait = "Wait for remote instance (default)",
            .no_wait = "Do not wait for remote instance",
            .keep_open = "Stay connected after script completes",
            .focus = "Unfocus the terminal and unmaximize the panel (default when opening files)",
            .no_focus = "Leave the terminal focus and panel unchanged",
            .no_sleep = "Do not sleep the main loop when idle",
            .no_alternate = "Do not use the alternate terminal screen",
            .trace_level = "Enable internal tracing (level of detail from 1-5)",
            .no_trace = "Do not enable internal tracing",
            .restore_session = "Restore the session for the current project",
            .restore_session_file = "Restore a session file",
            .remove_session_file = "Remove session file after restore",
            .show_input = "Open the input view on start",
            .show_log = "Open the log view on start",
            .log_stdout = "Log to stdout",
            .log_input = "Log input events",
            .language = "Force the language of the file to be opened",
            .list_languages = "Show available languages",
            .list_servers = "Show running instances",
            .json = "Output in JSON from script responses",
            .cbor = "Output in CBOR from script responses",
            .gui = "Open a GUI window",
            .no_syntax = "Disable syntax highlighting",
            .syntax_report_timing = "Report syntax highlighting time",
            .exec = "Execute commands",
            .run_command = "Run remaining command line as a command in a terminal",
            .run_in_terminal = "Run remaining command line in a terminal panel",
            .terminal = "Open a terminal (GUI) window",
            .hold = "Keep terminal window open",
            .wait_after_command = "Same as --hold",
            .title = "Set the initial terminal window title",
            .full_window = "Start terminal as a full window panel",
            .passthrough = "Start terminal in passthrough mode",
            .exec_file = "Execute commands from a file",
            .literal = "Disable :LINE and +LINE syntax",
            .scratch = "Open a scratch (temporary) buffer on start",
            .new_file = "Create a new untitled file on start",
            .no_stdin = "Ignore data passed on stdin",
            .file_name = "File name of buffer",
            .hidden = "Create the buffer hidden",
            .dark = "Use dark color scheme",
            .light = "Use light color scheme",
            .version = "Show build version and exit",
            .class = "Set window class",
        };

        pub const formats = .{ .frame_rate = "num", .trace_level = "num", .exec = "cmds", .exec_file = "file", .class = "name", .file_name = "name", .debug_socket = "path", .server = "path", .connect = "path" };

        pub const switches = .{
            .project = 'p',
            .no_persist = 'N',
            .frame_rate = 'f',
            .trace_level = 't',
            .language = 'l',
            .run_command = 'e',
            .run_in_terminal = 'r',
            .hold = 'H',
            .literal = 'L',
            .scratch = 'S',
            .new_file = 'n',
            .version = 'v',
            .no_connect = 'X',
        };

        project: ?[]const u8,
        dir: ?[]const u8,
        no_persist: bool,
        frame_rate: ?usize,
        debug_wait: bool,
        debug_dump_on_error: bool,
        debug_socket: ?[]const u8,
        server: ?[]const u8,
        connect: ?[]const u8,
        no_connect: bool,
        wait: bool,
        no_wait: bool,
        keep_open: bool,
        focus: bool,
        no_focus: bool,
        no_sleep: bool,
        no_alternate: bool,
        trace_level: u8 = 0,
        no_trace: bool,
        restore_session: bool,
        restore_session_file: ?[]const u8,
        remove_session_file: bool,
        show_input: bool,
        show_log: bool,
        log_stdout: bool,
        log_input: bool,
        language: ?[]const u8,
        list_languages: bool,
        list_servers: bool,
        json: bool,
        cbor: bool,
        gui: bool,
        no_syntax: bool,
        syntax_report_timing: bool,
        exec: ?[]const u8,
        exec_file: ?[]const u8,
        run_command: bool,
        run_in_terminal: bool,
        terminal: bool,
        hold: bool,
        wait_after_command: bool,
        title: ?[]const u8,
        full_window: bool,
        passthrough: bool,
        literal: bool,
        scratch: bool,
        new_file: bool,
        no_stdin: bool,
        file_name: ?[]const u8,
        hidden: bool,
        dark: bool,
        light: bool,
        version: bool,
        class: ?[]const u8,

        positional: struct {
            trailing: []const []const u8,
        },
    };

    const args_alloc = try init.minimal.args.toSlice(init.arena.allocator());
    @setEvalBranchQuota(2000);
    var args = flags.parse(io, init.environ_map, args_alloc, "flow", Flags, .{});

    if (args.wait and args.no_wait) {
        std.debug.print("--wait and --no-wait cannot be used together\n", .{});
        exit(1);
    }
    if (args.keep_open and args.no_wait) {
        std.debug.print("--keep-open and --no-wait cannot be used together\n", .{});
        exit(1);
    }
    if (args.focus and args.no_focus) {
        std.debug.print("--focus and --no-focus cannot be used together\n", .{});
        exit(1);
    }
    if (args.json and args.cbor) {
        std.debug.print("--json and --cbor cannot be used together\n", .{});
        exit(1);
    }
    if (args.exec != null and args.exec_file != null) {
        std.debug.print("--exec and --exec-file cannot be used together\n", .{});
        exit(1);
    }
    if (args.dir) |dir| {
        if (args.project != null) {
            std.debug.print("--project and --dir cannot be used together\n", .{});
            exit(1);
        }
        args.project = dir;
    }
    const terminal_mode = args.terminal or args.run_command;
    if (args.wait_after_command) args.hold = true;
    if (args.run_in_terminal and terminal_mode) {
        std.debug.print("-r/--run-in-terminal cannot be used with --terminal or -e/--run-command\n", .{});
        exit(1);
    }
    if (args.hold and !terminal_mode and !args.run_in_terminal) {
        std.debug.print("--hold needs --terminal, -e/--run-command or -r/--run-in-terminal\n", .{});
        exit(1);
    }
    if (args.title != null and !terminal_mode and !args.run_in_terminal) {
        std.debug.print("--title needs --terminal, -e/--run-command or -r/--run-in-terminal\n", .{});
        exit(1);
    }
    if (args.full_window and !terminal_mode) {
        std.debug.print("--full-window needs --terminal or -e/--run-command\n", .{});
        exit(1);
    }
    if (args.passthrough and !terminal_mode) {
        std.debug.print("--passthrough needs --terminal or -e/--run-command\n", .{});
        exit(1);
    }
    if (terminal_mode and args.connect != null) {
        std.debug.print("--terminal and --connect cannot be used together\n", .{});
        exit(1);
    }
    if (terminal_mode) args.connect = "disable";
    if (args.no_connect) {
        if (args.connect != null and !terminal_mode) {
            std.debug.print("--connect and --no-connect cannot be used together\n", .{});
            exit(1);
        }
        args.connect = "disable";
    }
    var script: ?ScriptExecutor.Script = if (args.exec_file) |file_name|
        load_script_file(a, file_name)
    else if (args.exec) |text|
        try ScriptExecutor.parse_exec(a, text)
    else
        null;
    errdefer if (script) |s| s.deinit();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};
    var stderr_buf: [4096]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
    const stderr = &stderr_file.interface;
    defer stderr.flush() catch {};

    if (args.version) {
        try stdout.writeAll(version_info);
        return 0;
    }

    const output: ?RcClient.Output = if (args.json)
        .{ .writer = stdout, .format = .json }
    else if (args.cbor)
        .{ .writer = stdout, .format = .cbor }
    else
        null;

    if (args.list_servers) {
        list_servers(a, stdout, stderr, output) catch |e| {
            try stderr.print("--list-servers failed: {t}\n", .{e});
            return 1;
        };
        return 0;
    }

    if (args.list_languages) {
        if (output) |out| {
            defer free_loaded_files();
            try list_languages.list_data(a, out);
            return 0;
        }
    }

    if (args.list_languages) {
        defer free_loaded_files();
        const NO_COLOR = if (init.environ_map.get("NO_COLOR")) |v| v.len > 0 else false;
        const CLICOLOR_FORCE = if (init.environ_map.get("CLICOLOR_FORCE")) |v| v.len > 0 else false;
        const tty: std.Io.Terminal = .{
            .writer = stdout,
            .mode = try std.Io.Terminal.Mode.detect(io, std.Io.File.stderr(), NO_COLOR, CLICOLOR_FORCE),
        };
        try list_languages.list(a, tty);
        return 0;
    }

    if (!build_options.gui and (args.gui or terminal_mode))
        launch_gui();

    if (init.environ_map.get("JITDEBUG")) |_| crash.set_jit_debugger(true);
    crash.install();
    restart_args = try get_restart_args(init.arena.allocator(), args.server, args.connect);
    if (build_options.gui and init.environ_map.get("JITDEBUG") == null)
        crash.set_restart_on_crash(
            init.arena.allocator(),
            try crash_restart_executable(init.arena.allocator()),
            restart_args,
            if (builtin.os.tag == .windows) {} else @ptrCast(init.minimal.environ.block.slice.ptr),
        ) catch |e| std.log.err("restart after crash unavailable: {t}", .{e});

    if (args.debug_wait) {
        std.debug.print("press return to start", .{});
        var reader = std.Io.File.stdin().reader(io, &.{});
        var buf: [1]u8 = undefined;
        _ = try reader.interface.readSliceAll(&buf);
    }

    if (c.setlocale(c.LC_ALL, "") == null) {
        try stderr.print("Failed to set locale. Is your locale valid?\n", .{});
        stderr.flush() catch {};
        exit(1);
    }

    thespian.stack_trace_on_errors = args.debug_dump_on_error;

    var ctx = try thespian.context.init(a, .{});
    defer ctx.deinit();
    if (args.debug_socket) |_| thespian.debug.enable(&ctx);

    const env = thespian.env.init();
    defer env.deinit();
    if (build_options.enable_tracy) {
        if (!args.no_trace) {
            env.enable_all_channels();
            env.on_trace(trace);
        }
    } else {
        if (args.trace_level != 0) {
            var threshold: usize = 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.debug);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.widget);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.event);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.input);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.receive);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.metronome);
                env.enable(thespian.channel.execute);
                env.enable(thespian.channel.link);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable(thespian.channel.send);
            }
            threshold += 1;
            if (args.trace_level >= threshold) {
                env.enable_all_channels();
            }

            env.on_trace(trace_to_file);
        }
    }

    const log_proc = try log.spawn(&ctx, a, env);
    defer log_proc.deinit();
    log.set_std_log_pid(log_proc.ref());
    if (args.json or args.cbor or script != null) try log_proc.send(.{ "stdout", "stderr" });
    defer log.set_std_log_pid(null);

    env.set("no-persist", args.no_persist);
    if (args.restore_session_file) |file| {
        env.str_set("restore-session-file", file);
    } else if (args.restore_session) {
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        const project_dir = args.project orelse ".";
        if (std.Io.Dir.cwd().realPathFile(get_io(), project_dir, &path_buf)) |len| {
            if (get_session_file_name(a, path_buf[0..len])) |session_file| {
                defer a.free(session_file);
                env.str_set("restore-session-file", session_file);
            } else |_| {}
        } else |_| {}
    }
    env.set("remove-session-file", args.remove_session_file);
    env.set("no-alternate", args.no_alternate);
    env.set("show-input", args.show_input);
    env.set("show-log", args.show_log);
    env.set("log-stdout", args.log_stdout);
    env.set("log-input", args.log_input);
    env.set("no-sleep", args.no_sleep);
    env.set("no-syntax", args.no_syntax);
    env.set("syntax-report-timing", args.syntax_report_timing);
    env.set("dump-stack-trace", args.debug_dump_on_error);
    if (args.frame_rate) |s| env.num_set("frame-rate", @intCast(s));
    env.proc_set("log", log_proc.ref());
    if (args.class) |s| env.str_set("window-class", s);
    var rc_socket_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (get_rc_socket_path(args.server, &rc_socket_buf)) |rc_socket| {
        if (rc_socket) |path| env.str_set("rc-socket", path);
    } else |e| switch (e) {
        error.InvalidServerName => {
            std.debug.print("invalid --server value: '{s}'\n", .{args.server orelse ""});
            exit(1);
        },
        else => std.log.err("remote control socket unavailable: {t}", .{e}),
    }

    if (args.debug_socket) |path| {
        const path_z = try init.arena.allocator().dupeSentinel(u8, path, 0);
        debug_console = try thespian.debug.unx_create(&ctx, path_z, .file, "flow> ");
    }

    var eh = thespian.make_exit_handler({}, print_exit_status);
    var client_eh = thespian.make_exit_handler({}, client_exit_status);
    var rc_connect_buf: [std.posix.PATH_MAX]u8 = undefined;
    var connect_env_var: ?[]const u8 = null;
    const connect = if (args.connect) |name|
        if (std.mem.eql(u8, name, "disable")) null else name
    else if (get_flow_env(.SOCKET, &connect_env_var)) |v| if (v.len > 0) v else null else null;
    const stdin_input = if (args.no_stdin) null else StdinReader.detect(io);
    StdinReader.restore_console_input();
    const create_buffer = stdin_input != null or args.new_file or args.scratch or args.file_name != null;
    if (args.language) |s| if (!create_buffer) env.str_set("language", s);
    const connect_path = if (connect) |name| resolve_rc_socket_name(name, &rc_connect_buf) catch |e| {
        std.debug.print("invalid {s} value: '{s}': {t}\n", .{ if (args.connect != null) "--connect" else connect_env_var orelse FlowEnv.SOCKET.names().short, name, e });
        exit(1);
    } else null;

    var links: std.ArrayList(file_link.Dest) = .empty;
    defer links.deinit(a);
    var prev: ?*file_link.Dest = null;
    var line_next: ?usize = null;
    var offset_next: ?usize = null;
    const link_args: []const []const u8 = if (args.run_command or args.run_in_terminal) &.{} else args.positional.trailing;
    for (link_args) |arg| {
        if (arg.len == 0) continue;

        if (!args.literal and arg[0] == '+') {
            if (arg.len > 2 and arg[1] == 'b') {
                const offset = try std.fmt.parseInt(usize, arg[2..], 10);
                if (prev) |p| switch (p.*) {
                    .file => |*file| {
                        file.offset = offset;
                        continue;
                    },
                    else => {},
                };
                offset_next = offset;
                line_next = null;
            } else {
                const line = try std.fmt.parseInt(usize, arg[1..], 10);
                if (prev) |p| switch (p.*) {
                    .file => |*file| {
                        file.line = line;
                        continue;
                    },
                    else => {},
                };
                line_next = line;
                offset_next = null;
            }
            continue;
        }

        const curr = try links.addOne(a);
        curr.* = if (args.literal)
            .{ .file = .{ .path = arg } }
        else if (is_directory(arg))
            .{ .dir = .{ .path = arg } }
        else switch (try file_link.parse(arg)) {
            .url => .{ .file = .{ .path = arg } },
            else => |link| link,
        };
        prev = curr;

        if (line_next) |line| {
            switch (curr.*) {
                .file => |*file| {
                    file.line = line;
                    line_next = null;
                },
                else => {},
            }
        }
        if (offset_next) |offset| {
            switch (curr.*) {
                .file => |*file| {
                    file.offset = offset;
                    offset_next = null;
                },
                else => {},
            }
        }
    }

    var file_name = args.file_name;
    if (connect != null) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = real_dir_path(".", &cwd_buf);
        for (links.items) |*link| switch (link.*) {
            .file => |*file| file.path = try std.fs.path.resolve(init.arena.allocator(), &.{ cwd, file.path }),
            else => {},
        };
        if (file_name) |name| if (!args.scratch) {
            file_name = try std.fs.path.resolve(init.arena.allocator(), &.{ cwd, name });
        };
    }

    if (connect != null and args.project == null and links.items.len == 0 and script == null and
        !create_buffer and !args.dark and !args.light and !args.run_in_terminal)
    {
        std.debug.print("nothing to do\n", .{});
        exit(1);
    }

    const main_proc = if (connect_path) |path| blk: {
        const terminal = get_flow_terminal(path);
        break :blk (try RcClient.spawn(a, &ctx, &client_eh, env, path, .{
            .track = if (args.no_wait) .none else .full,
            .verbose = args.log_stdout,
            .terminal = terminal,
            .focus_mode = if (terminal == null or args.no_focus) .never else if (args.focus) .always else if (args.hidden) .never else .auto,
            .output = if (script != null) output orelse .{ .writer = stdout, .format = .text } else null,
            .when_done = if (args.keep_open) .keep_open else .disconnect,
            .io = io,
        })).pid.?;
    } else try tui.spawn(a, &ctx, &eh, env);
    defer main_proc.deinit();

    var have_project = false;
    var have_file = false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (args.project) |project| {
        if (connect != null)
            try main_proc.send(.{ "request", "confirm_open_project", .{real_dir_path(project, &path_buf)} })
        else
            try main_proc.send(.{ "cmd", "open_project_dir", .{project} });
        have_project = true;
    }
    for (links.items) |link| switch (link) {
        .dir => |dir| {
            if (have_project) {
                std.debug.print("more than one project directory is not allowed\n", .{});
                exit(1);
            }
            if (connect != null)
                try main_proc.send(.{ "request", "open_directory", .{real_dir_path(dir.path, &path_buf)} })
            else
                try main_proc.send(.{ "cmd", "open_project_dir", .{dir.path} });
            have_project = true;
        },
        else => {
            have_file = true;
        },
    };

    for (links.items) |link| {
        try file_link.navigate(main_proc.ref(), &link);
    }

    if (!have_file and connect == null) {
        if (!have_project)
            try main_proc.send(.{ "cmd", "open_project_cwd" });
        try main_proc.send(.{ "cmd", "show_home" });
    }
    if (terminal_mode) {
        const command_argv: []const []const u8 = if (args.run_command) args.positional.trailing else &.{};
        const on_exit: enum { quit, wait } = if (args.hold) .wait else .quit;
        const layout: enum { maximized, full_window } = if (args.full_window) .full_window else .maximized;
        const input_mode: enum { terminal, passthrough } = if (args.passthrough) .passthrough else .terminal;
        try main_proc.send(.{ "cmd", "start_terminal_mode", .{ command_argv, on_exit, args.title orelse "", layout, input_mode } });
    }
    if (args.run_in_terminal) {
        const on_exit: enum { quit, wait } = if (args.hold) .wait else .quit;
        const track: enum { none, full } = if (connect != null and !args.no_wait) .full else .none;
        const run_args = .{ args.positional.trailing, on_exit, args.title orelse "", track };
        if (connect != null)
            try main_proc.send(.{ "request", "open_terminal_argv", run_args })
        else
            try main_proc.send(.{ "cmd", "open_terminal_argv", run_args });
    }

    if (args.dark or args.light) {
        const scheme = if (args.dark) "dark" else "light";
        if (connect != null)
            try main_proc.send(.{ "request", "force_color_scheme", .{scheme} })
        else
            try main_proc.send(.{ "cmd", "force_color_scheme", .{scheme} });
    }

    var exec_eh = thespian.make_exit_handler({}, ignore_exit_status);
    var disconnect_buf: [16]u8 = undefined;
    const then_disconnect: ?thespian.message = if (connect != null) try thespian.message.fmtbuf(&disconnect_buf, .{"disconnect"}) else null;
    const kind: enum { new_file, scratch, stdin, file } = if (args.new_file)
        .new_file
    else if (args.scratch)
        .scratch
    else if (stdin_input != null)
        .stdin
    else if (file_name != null)
        .file
    else
        .scratch;
    const visibility: enum { shown, hidden } = if (args.hidden) .hidden else .shown;
    const language: ?[]const u8 = if (args.language) |language|
        language
    else if (args.new_file and stdin_input != null)
        "conf"
    else
        null;

    if (stdin_input) |input| {
        const s = script;
        script = null;
        // the remote client stays connected until the reader and the script release it
        var release_buf: [16]u8 = undefined;
        const then_release: ?thespian.message = if (connect != null) try thespian.message.fmtbuf(&release_buf, .{"release"}) else null;
        if (then_release != null) {
            try main_proc.send(.{"hold"});
            if (s != null) try main_proc.send(.{"hold"});
        }
        var buf: [thespian.max_message_size]u8 = undefined;
        try StdinReader.spawn(a, &ctx, &exec_eh, env, main_proc.ref(), input, try thespian.message.fmtbuf(&buf, .{
            kind,
            file_name,
            language,
            visibility,
        }), s, then_release);
        if (then_disconnect) |m| try main_proc.send_raw(m);
    } else {
        if (create_buffer) {
            if (connect != null)
                try main_proc.send(.{ "request", "create_buffer", .{ kind, file_name, language, visibility } })
            else
                try main_proc.send(.{ "cmd", "create_buffer", .{ kind, file_name, language, visibility } });
        }
        if (script) |s| {
            script = null;
            try ScriptExecutor.spawn(a, &ctx, &exec_eh, env, main_proc.ref(), s, then_disconnect);
        } else if (then_disconnect) |m|
            try main_proc.send_raw(m);
    }

    if (renderer.needs_main_thread and connect == null) {
        const ctx_thread = try std.Thread.spawn(.{}, run_context, .{&ctx});
        renderer.run_main_thread();
        ctx_thread.join();
    } else {
        ctx.run();
    }

    if (want_restart) if (want_restart_with_sudo) restart_with_sudo() else restart();
    if (builtin.mode == .debug) {
        free_loaded_files();
        drain_stdin();
        return final_exit_status; // let the leak check run
    }
    exit(final_exit_status);
}

fn run_context(ctx: *thespian.context) void {
    ctx.run();
    renderer.cancel_main_thread();
}

var final_exit_status: u8 = 0;
var debug_console: ?thespian.pid = null;
var want_restart: bool = false;
var restart_args: []const [:0]const u8 = &.{};

/// command line arguments a restart carries over
fn get_restart_args(allocator: std.mem.Allocator, server: ?[]const u8, connect: ?[]const u8) error{OutOfMemory}![]const [:0]const u8 {
    var list: std.ArrayList([:0]const u8) = .empty;
    if (server) |name| try list.appendSlice(allocator, &.{ "--server", try allocator.dupeSentinel(u8, name, 0) });
    if (connect) |name| if (std.mem.eql(u8, name, "disable"))
        try list.appendSlice(allocator, &.{ "--connect", "disable" });
    return list.items;
}

fn crash_restart_executable(allocator: std.mem.Allocator) ![:0]const u8 {
    if (builtin.os.tag != .windows) return bin_path.resolve_executable(allocator, current_argv0());
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.executablePath(get_io(), &buf);
    return allocator.dupeSentinel(u8, buf[0..len], 0);
}

fn append_restart_args(argv: *std.ArrayList(?[*:0]const u8)) error{OutOfMemory}!void {
    const allocator = get_init().gpa;
    if (pending_restart_session_file()) |path|
        try argv.appendSlice(allocator, &.{ "--restore-session-file", path.ptr, "--remove-session-file" })
    else
        try argv.append(allocator, "--restore-session");
    for (restart_args) |arg| try argv.append(allocator, arg.ptr);
    try argv.append(allocator, null);
}
var want_restart_with_sudo: bool = false;
var have_global_init = false;
var global_init: std.process.Init = undefined;

fn ignore_exit_status(_: void, _: []const u8) void {}

fn load_script_file(allocator: std.mem.Allocator, file_name: []const u8) ScriptExecutor.Script {
    const content = std.Io.Dir.cwd().readFileAlloc(get_io(), file_name, allocator, .unlimited) catch |e| {
        std.debug.print("{s}: cannot read script: {t}\n", .{ file_name, e });
        exit(1);
    };
    defer allocator.free(content);
    var diag: ScriptExecutor.Diagnostic = .{};
    return ScriptExecutor.parse_file(allocator, content, &diag) catch |e| {
        std.debug.print("{s}:{d}: {t}: {s}\n", .{ file_name, diag.line, e, diag.text });
        exit(1);
    };
}

fn client_exit_status(_: void, msg: []const u8) void {
    if (std.mem.startsWith(u8, msg, RcClient.exit_terminal_prefix)) {
        print_exit_status({}, "normal");
        final_exit_status = std.fmt.parseInt(u8, msg[RcClient.exit_terminal_prefix.len..], 10) catch 1;
        return;
    }
    if (!std.mem.eql(u8, msg, RcClient.exit_failed)) return print_exit_status({}, msg);
    print_exit_status({}, "normal");
    final_exit_status = 1;
}

pub fn print_exit_status(_: void, msg: []const u8) void {
    if (debug_console) |p| {
        p.send(.{"shutdown"}) catch {};
        p.deinit();
        debug_console = null;
    }
    if (builtin.mode == .debug) log.shutdown();
    if (std.mem.eql(u8, msg, "normal")) {
        return;
    } else if (std.mem.eql(u8, msg, "restart")) {
        want_restart = true;
    } else {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_writer = std.Io.File.stderr().writerStreaming(global_init.io, &stderr_buffer);
        stderr_writer.interface.print("\n" ++ application_name ++ " ERROR: {s}\n", .{msg}) catch {};
        stderr_writer.flush() catch {};
        final_exit_status = 1;
    }
}

pub fn set_restart_with_sudo() void {
    want_restart_with_sudo = true;
}

fn trace(m: thespian.message.c_buffer_type) callconv(.c) void {
    thespian.message.from(m).to_json_cb(trace_json);
}

fn trace_json(json: thespian.message.json_string_view) callconv(.c) void {
    const callstack_depth = 10;
    ___tracy_emit_message(json.base, json.len, callstack_depth);
}
extern fn ___tracy_emit_message(txt: [*]const u8, size: usize, callstack: c_int) void;

var trace_mutex: std.Io.Mutex = .init;

fn trace_to_file(m: thespian.message.c_buffer_type) callconv(.c) void {
    trace_mutex.lockUncancelable(global_init.io);
    defer trace_mutex.unlock(global_init.io);

    const State = struct {
        file: std.Io.File,
        file_writer: std.Io.File.Writer,
        last_time: i64,
        var state: ?@This() = null;
        var trace_buffer: [4096]u8 = undefined;

        fn write_tdiff(writer: anytype, tdiff: i64) !void {
            const msi = @divFloor(tdiff, std.time.us_per_ms);
            if (msi < 10) {
                const d: f64 = @floatFromInt(tdiff);
                const ms = d / std.time.us_per_ms;
                _ = try writer.print("{d:6.2} ", .{ms});
            } else {
                const ms: u64 = @intCast(msi);
                _ = try writer.print("{d:6} ", .{ms});
            }
        }
    };
    const a = std.heap.c_allocator;
    var state: *State = &(State.state orelse init: {
        var path: std.Io.Writer.Allocating = .init(a);
        defer path.deinit();
        path.writer.print("{s}{c}trace.log", .{ get_state_dir(null) catch return, sep }) catch return;
        const file = std.Io.Dir.createFileAbsolute(global_init.io, path.written(), .{}) catch return;
        State.state = .{
            .file = file,
            .file_writer = file.writer(global_init.io, &State.trace_buffer),
            .last_time = get_now().toMicroseconds(),
        };
        break :init State.state.?;
    });
    const writer = &state.file_writer.interface;

    const ts = get_now().toMicroseconds();
    State.write_tdiff(writer, ts - state.last_time) catch {};
    state.last_time = ts;

    var stream: std.json.Stringify = .{ .writer = writer };
    var iter: []const u8 = m.base[0..m.len];
    cbor.JsonWriter.jsonWriteValue(&stream, &iter) catch {};
    _ = writer.write("\n") catch {};
    writer.flush() catch {};
}

pub fn exit(status: u8) noreturn {
    drain_stdin();
    std.process.exit(status);
}

fn drain_stdin() void {
    if (builtin.os.tag == .linux) {
        // drain stdin so we don't leave junk at the next prompt
        _ = std.os.linux.syscall3(.ioctl, @as(usize, @bitCast(@as(isize, std.posix.STDIN_FILENO))), std.os.linux.T.CFLSH, 0);
    }
}

pub fn free_config(allocator: std.mem.Allocator, arena: ?*std.heap.ArenaAllocator) void {
    const arena_ = arena orelse return;
    arena_.deinit();
    allocator.destroy(arena_);
}

var config_mutex: std.Io.Mutex = .init;

var loaded_files_mutex: std.Io.Mutex = .init;
var loaded_files: std.StringArrayHashMapUnmanaged(void) = .empty;

pub fn record_loaded_file(file_name: []const u8) void {
    const io = global_init.io;
    const allocator = global_init.gpa;
    loaded_files_mutex.lockUncancelable(io);
    defer loaded_files_mutex.unlock(io);
    if (loaded_files.contains(file_name)) return;
    const owned = allocator.dupe(u8, file_name) catch return;
    loaded_files.put(allocator, owned, {}) catch allocator.free(owned);
}

fn free_loaded_files() void {
    const allocator = global_init.gpa;
    for (loaded_files.keys()) |file_name| allocator.free(file_name);
    loaded_files.deinit(allocator);
    loaded_files = .empty;
}

pub fn write_loaded_files_to_writer(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const io = global_init.io;
    loaded_files_mutex.lockUncancelable(io);
    defer loaded_files_mutex.unlock(io);
    for (loaded_files.keys()) |file_name| try writer.print("{s}\n", .{file_name});
}

pub fn exists_config(T: type) bool {
    config_mutex.lockUncancelable(global_init.io);
    defer config_mutex.unlock(global_init.io);
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = get_app_config_file_name(application_name, @typeName(T), &file_name_buffer) catch return false;
    var file = std.Io.Dir.openFileAbsolute(global_init.io, file_name, .{ .mode = .read_only }) catch return false;
    defer file.close(global_init.io);
    return true;
}

fn get_default(T: type) T {
    return switch (@typeInfo(T)) {
        .array => &.{},
        .pointer => |info| switch (info.size) {
            .slice => &.{},
            else => @compileError("unsupported config type " ++ @typeName(T)),
        },
        else => .{},
    };
}

pub fn read_config(T: type, allocator: std.mem.Allocator) struct { T, ?*std.heap.ArenaAllocator } {
    config_mutex.lockUncancelable(global_init.io);
    defer config_mutex.unlock(global_init.io);
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = get_app_config_file_name(application_name, @typeName(T), &file_name_buffer) catch return .{ get_default(T), null };
    const arena = allocator.create(std.heap.ArenaAllocator) catch return .{ get_default(T), null };
    arena.* = .init(allocator);
    var bufs: [][]const u8 = &[_][]const u8{};
    var conf: T = get_default(T);
    _ = read_config_file(T, arena.allocator(), &conf, &bufs, file_name);
    read_nested_include_files(T, arena.allocator(), &conf, &bufs, file_name);
    return .{ conf, arena };
}

// returns true if the file was found
fn read_config_file(T: type, allocator: std.mem.Allocator, conf: *T, bufs: *[][]const u8, file_name: []const u8) bool {
    const err: anyerror = blk: {
        if (std.mem.endsWith(u8, file_name, ".json")) if (read_json_config_file(T, allocator, conf, bufs, file_name)) return true else |e| break :blk e;
        if (read_text_config_file(T, allocator, conf, bufs, file_name)) return true else |e| break :blk e;
    };
    switch (err) {
        error.FileNotFound => return false,
        else => |e| std.log.err("error reading config file '{s}': {s}", .{ file_name, @errorName(e) }),
    }
    return true;
}

fn read_text_config_file(T: type, allocator: std.mem.Allocator, conf: *T, bufs_: *[][]const u8, file_name: []const u8) !void {
    var file = try std.Io.Dir.openFileAbsolute(global_init.io, file_name, .{ .mode = .read_only });
    defer file.close(global_init.io);
    record_loaded_file(file_name);
    const stat = try file.stat(global_init.io);
    const content = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(content);
    _ = try file.readPositionalAll(global_init.io, content, 0);
    return parse_text_config_file(T, allocator, conf, bufs_, file_name, content);
}

pub fn parse_text_config_file(T: type, allocator: std.mem.Allocator, conf: *T, bufs_: *[][]const u8, file_name: []const u8, content: []const u8) !void {
    var cbor_buf: std.Io.Writer.Allocating = .init(allocator);
    defer cbor_buf.deinit();
    const writer = &cbor_buf.writer;
    var it = std.mem.splitScalar(u8, content, '\n');
    var lineno: u32 = 0;
    while (it.next()) |line| {
        lineno += 1;
        if (line.len == 0 or line[0] == '#')
            continue;
        const spc = std.mem.indexOfScalar(u8, line, ' ') orelse {
            std.log.err("{s}:{}: {s} missing value", .{ file_name, lineno, line });
            continue;
        };
        const name = line[0..spc];
        const value_str = line[spc + 1 ..];
        const cb = cbor.fromJsonAlloc(allocator, value_str) catch {
            std.log.err("{s}:{}: {s} has bad value: {s}", .{ file_name, lineno, name, value_str });
            continue;
        };
        defer allocator.free(cb);
        try cbor.writeValue(writer, name);
        try writer.writeAll(cb);
    }
    const cb = try cbor_buf.toOwnedSlice();
    var bufs = std.ArrayList([]const u8).fromOwnedSlice(bufs_.*);
    bufs.append(allocator, cb) catch @panic("OOM:read_text_config_file");
    bufs_.* = bufs.toOwnedSlice(allocator) catch @panic("OOM:read_text_config_file");
    return read_cbor_config(T, allocator, conf, file_name, cb);
}

fn read_json_config_file(T: type, allocator: std.mem.Allocator, conf: *T, bufs_: *[][]const u8, file_name: []const u8) !void {
    var file = try std.Io.Dir.openFileAbsolute(global_init.io, file_name, .{ .mode = .read_only });
    defer file.close(global_init.io);
    record_loaded_file(file_name);
    const stat = try file.stat(global_init.io);
    const json = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(json);
    _ = try file.readPositionalAll(global_init.io, json, 0);
    const cbor_buf: []u8 = try allocator.alloc(u8, json.len);
    var bufs = std.ArrayList([]const u8).fromOwnedSlice(bufs_.*);
    bufs.append(allocator, cbor_buf) catch @panic("OOM:read_json_config_file");
    bufs_.* = bufs.toOwnedSlice(allocator) catch @panic("OOM:read_json_config_file");
    const cb = try cbor.fromJson(json, cbor_buf);
    var iter = cb;
    _ = try cbor.decodeMapHeader(&iter);
    return read_cbor_config(T, allocator, conf, file_name, iter);
}

fn read_cbor_config(
    T: type,
    allocator: std.mem.Allocator,
    conf: *T,
    file_name: []const u8,
    cb: []const u8,
) !void {
    var iter = cb;
    var field_name: []const u8 = undefined;
    while (cbor.matchString(&iter, &field_name) catch |e| switch (e) {
        error.TooShort => return,
        else => return e,
    }) {
        var known = false;
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |struct_field_name, struct_field_type|
            if (comptime std.mem.eql(u8, "include_files", struct_field_name)) {
                if (std.mem.eql(u8, field_name, struct_field_name)) {
                    known = true;
                    var value: struct_field_type = undefined;
                    if (try cbor.matchValue(&iter, cbor.extract(&value))) {
                        if (conf.include_files.len > 0) {
                            std.log.err("{s}: ignoring nested 'include_files' value '{s}'", .{ file_name, value });
                        } else {
                            @field(conf, struct_field_name) = value;
                        }
                    } else {
                        try cbor.skipValue(&iter);
                        std.log.err("invalid value for key '{s}'", .{field_name});
                    }
                }
            } else if (std.mem.eql(u8, field_name, struct_field_name)) {
                known = true;
                switch (struct_field_type) {
                    u24, ?u24 => {
                        var value: []const u8 = undefined;
                        if (try cbor.matchValue(&iter, cbor.extract(&value))) {
                            const color_ = color.RGB.from_string(value);
                            if (color_) |color__|
                                @field(conf, struct_field_name) = color__.to_u24()
                            else
                                std.log.err("invalid value for key '{s}'", .{field_name});
                        } else {
                            try cbor.skipValue(&iter);
                            std.log.err("invalid value for key '{s}'", .{field_name});
                        }
                    },
                    else => {
                        var value: struct_field_type = undefined;
                        if (try cbor.matchValue(&iter, cbor.extractAlloc(&value, allocator))) {
                            @field(conf, struct_field_name) = value;
                        } else {
                            try cbor.skipValue(&iter);
                            std.log.err("invalid value for key '{s}'", .{field_name});
                        }
                    },
                }
            };
        if (!known) {
            try cbor.skipValue(&iter);
            std.log.err("unknown config value '{s}' ignored", .{field_name});
        }
    }
}

fn read_nested_include_files(T: type, allocator: std.mem.Allocator, conf: *T, bufs: *[][]const u8, file_name: []const u8) void {
    if (conf.include_files.len == 0) return;
    const config_dir = std.fs.path.dirname(file_name) orelse "";
    var it = std.mem.splitScalar(u8, conf.include_files, std.fs.path.delimiter);
    while (it.next()) |include_path| {
        if (include_path.len == 0) continue;
        var path_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(include_path))
            include_path
        else
            std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ config_dir, sep, include_path }) catch {
                std.log.err("config include file path '{s}' is too long", .{include_path});
                continue;
            };
        if (!read_config_file(T, allocator, conf, bufs, path))
            std.log.err("config include file '{s}' is not found", .{path});
    }
}

pub const ConfigWriteError = error{ CreateConfigFileFailed, WriteConfigFileFailed, WriteFailed };

pub fn write_config(data: anytype, allocator: std.mem.Allocator) (ConfigDirError || ConfigWriteError)!void {
    const T = @TypeOf(data);
    config_mutex.lockUncancelable(global_init.io);
    defer config_mutex.unlock(global_init.io);
    _ = allocator;
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = try get_app_config_file_name(application_name, @typeName(T), &file_name_buffer);
    var atomic = create_config_file_atomic(file_name) catch |e| {
        std.log.err("createFileAtomic failed with {any} for: {s}", .{ e, file_name });
        return error.CreateConfigFileFailed;
    };
    defer atomic.deinit(global_init.io);
    var buf: [4096]u8 = undefined;
    var writer = atomic.file.writer(global_init.io, &buf);

    try writer.interface.print(
        \\# This file is written by flow when settings are changed interactively. You may
        \\# edit values by hand, but not comments. Comments will be overwritten. Values
        \\# configured to the default value will be automatically commented and possibly
        \\# updated if the default value changes. To store values that cannot be changed
        \\# by flow, put them in a new file and reference it in the include_files
        \\# configuration option at the end of this file. include_files are never
        \\# modified by flow.
        \\
        \\
    , .{});

    write_config_to_writer_no_header(T, data, &writer.interface) catch |e| {
        std.log.err("write file failed with {any} for: {s}", .{ e, file_name });
        return error.WriteConfigFileFailed;
    };
    writer.flush() catch return error.WriteFailed;
    atomic.replace(global_init.io) catch |e| {
        std.log.err("replace failed with {any} for: {s}", .{ e, file_name });
        return error.WriteConfigFileFailed;
    };
}

fn create_config_file_atomic(file_name: []const u8) !std.Io.File.Atomic {
    const io = global_init.io;
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, file_name, .{ .replace = true });
    errdefer atomic.deinit(io);
    if (std.Io.Dir.openFileAbsolute(io, file_name, .{})) |existing| {
        defer existing.close(io);
        if (existing.stat(io)) |s| atomic.file.setPermissions(io, s.permissions) catch {} else |_| {}
    } else |_| {}
    return atomic;
}

pub fn write_config_to_writer(comptime T: type, data: T, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print(
        \\# This file is generated by flow and updated when opened by an interactive
        \\# command. You may edit values by hand, but not comments. Comments will be
        \\# overwritten. Values configured to the default value will be automatically
        \\# commented and possibly updated if the default value changes. To store
        \\# values that cannot be changed by flow, put them in a new file and reference
        \\# it in the include_files configuration option at the end of this file.
        \\# include_files are never modified by flow.
        \\
        \\
    , .{});
    return write_config_to_writer_no_header(T, data, writer);
}

pub fn write_config_to_writer_no_header(comptime T: type, data: T, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const default: T = .{};
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, field_type| {
        var is_default = false;
        if (config_eql(
            T,
            field_type,
            @field(data, field_name),
            @field(default, field_name),
        )) {
            try writer.print("# {s} ", .{field_name});
            is_default = true;
        } else {
            try writer.print("{s} ", .{field_name});
        }
        try write_config_value(field_type, @field(data, field_name), writer);
        try writer.print("\n", .{});
        if (!is_default) {
            try writer.print("# default value: ", .{});
            try write_config_value(field_type, @field(default, field_name), writer);
            try writer.print("\n", .{});
        }
        try writer.print("# value type: ", .{});
        try write_config_value_description(T, field_type, field_name, writer);
        try writer.print("\n", .{});
        try writer.print("\n", .{});
    }
}

pub fn write_non_default_config_to_writer(comptime T: type, data: T, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const default: T = .{};
    var count: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, field_type| {
        if (!config_eql(T, field_type, @field(data, field_name), @field(default, field_name))) {
            try writer.print("{s} ", .{field_name});
            try write_config_value(field_type, @field(data, field_name), writer);
            try writer.print("\n", .{});
            count += 1;
        }
    }
    if (count == 0) try writer.writeAll("(all defaults)\n");
}

fn write_config_value(T: type, value: T, writer: *std.Io.Writer) !void {
    switch (T) {
        u24 => try write_color_value(value, writer),
        ?u24 => if (value) |v|
            try write_color_value(v, writer)
        else
            try writer.writeAll("null"),
        f32, f64 => try writer.print("{:.2}", .{value}),
        else => {
            var s: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .minified } };
            try s.write(value);
        },
    }
}

fn write_config_value_description(T: type, field_type: type, comptime field_name: []const u8, writer: *std.Io.Writer) !void {
    switch (@typeInfo(field_type)) {
        .int => switch (field_type) {
            u24 => try writer.print("24 bit hex color value in quotes", .{}),
            usize => try writer.print("positive integer", .{}),
            u8 => try writer.print("positive integer up to 255", .{}),
            u16 => try writer.print("positive integer up to {d}", .{std.math.maxInt(u16)}),
            else => unsupported_error(T, field_type),
        },
        .bool => try writer.print("true or false", .{}),
        .float => try writer.print("fractional number", .{}),
        .@"enum" => {
            var first = true;
            try writer.print("one of ", .{});
            for (std.meta.tags(field_type)) |tag| {
                if (first) first = false else try writer.print(", ", .{});
                try writer.print("\"{t}\"", .{tag});
            }
        },
        .optional => |info| switch (@typeInfo(info.child)) {
            else => {
                try write_config_value_description(T, info.child, field_name, writer);
                try writer.print(" or null", .{});
            },
        },
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) {
                if (std.mem.eql(u8, field_name, "include_files"))
                    try writer.print("quoted string of {c} separated paths", .{std.fs.path.delimiter})
                else
                    try writer.print("quoted string", .{});
            } else if (info.child == u16)
                try writer.print("quoted string (u16)", .{})
            else if (info.child == []const u8)
                try writer.print("list of quoted strings", .{})
            else if (info.child == @import("config").IdleAction) {
                try writer.print("list of idle actions (available actions: ", .{});
                var first = true;
                for (std.meta.tags(@import("config").IdleAction)) |tag| {
                    if (first) first = false else try writer.print(", ", .{});
                    try writer.print("\"{t}\"", .{tag});
                }
                try writer.print(")", .{});
            } else unsupported_error(T, info.child),
            else => unsupported_error(T, info.child),
        },
        else => unsupported_error(T, field_type),
    }
}

fn unsupported_error(config_type: type, value_type: type) void {
    @compileError("unsupported config type in " ++ @typeName(config_type) ++ ": " ++ @typeName(value_type));
}

fn write_color_value(value: u24, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var hex: [7]u8 = undefined;
    try writer.writeByte('"');
    try writer.writeAll(color.RGB.to_string(color.RGB.from_u24(value), &hex));
    try writer.writeByte('"');
}

pub fn config_eql(config_type: type, T: type, a: T, b: T) bool {
    switch (T) {
        []const u8 => return std.mem.eql(u8, a, b),
        []const []const u8 => {
            if (a.len != b.len) return false;
            for (a, 0..) |x, i| if (!config_eql(config_type, []const u8, x, b[i])) return false;
            return true;
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => return a == b,
        .optional => |info| {
            if (a == null and b == null)
                return true;
            if (a == null or b == null)
                return false;
            return config_eql(config_type, info.child, a.?, b.?);
        },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (a.len != b.len) return false;
                for (a, 0..) |x, i| if (!config_eql(config_type, info.child, x, b[i])) return false;
                return true;
            },
            else => unsupported_error(config_type, T),
        },
        else => {},
    }
    unsupported_error(config_type, T);
}

pub fn read_keybind_namespace(allocator: std.mem.Allocator, namespace_name: []const u8) ?[]const u8 {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = get_keybind_namespace_file_name(namespace_name, &file_name_buffer) catch return null;
    var file = std.Io.Dir.openFileAbsolute(global_init.io, file_name, .{ .mode = .read_only }) catch return null;
    defer file.close(global_init.io);
    record_loaded_file(file_name);
    const stat = file.stat(global_init.io) catch return null;
    const buf = allocator.alloc(u8, @intCast(stat.size)) catch return null;
    const size = file.readPositionalAll(global_init.io, buf, 0) catch {
        allocator.free(buf);
        return null;
    };
    return buf[0..size];
}

pub fn write_keybind_namespace(namespace_name: []const u8, content: []const u8) !void {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = try get_keybind_namespace_file_name(namespace_name, &file_name_buffer);
    return write_config_file_atomic(file_name, content);
}

pub fn list_keybind_namespaces(allocator: std.mem.Allocator) ![]const []const u8 {
    var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    var dir = try std.Io.Dir.openDirAbsolute(global_init.io, try get_keybind_namespaces_directory(&dir_buffer, null), .{ .iterate = true });
    defer dir.close(global_init.io);
    var result: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (try iter.next(global_init.io)) |entry| {
        switch (entry.kind) {
            .file, .sym_link => try result.append(allocator, try allocator.dupe(u8, std.fs.path.stem(entry.name))),
            else => continue,
        }
    }
    return result.toOwnedSlice(allocator);
}

pub fn read_theme(allocator: std.mem.Allocator, theme_name: []const u8) ?[]const u8 {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = get_theme_file_name(theme_name, &file_name_buffer) catch return null;
    var file = std.Io.Dir.openFileAbsolute(global_init.io, file_name, .{ .mode = .read_only }) catch return null;
    defer file.close(global_init.io);
    record_loaded_file(file_name);
    const stat = file.stat(global_init.io) catch return null;
    const buf = allocator.alloc(u8, @intCast(stat.size)) catch return null;
    const size = file.readPositionalAll(global_init.io, buf, 0) catch |e| {
        std.log.err("Error reading theme file: {t}", .{e});
        allocator.free(buf);
        return null;
    };
    return buf[0..size];
}

pub fn write_theme(theme_name: []const u8, content: []const u8) !void {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = try get_theme_file_name(theme_name, &file_name_buffer);
    return write_config_file_atomic(file_name, content);
}

fn write_config_file_atomic(file_name: []const u8, content: []const u8) !void {
    var atomic = try create_config_file_atomic(file_name);
    defer atomic.deinit(global_init.io);
    var buf: [4096]u8 = undefined;
    var file_writer = atomic.file.writer(global_init.io, &buf);
    try file_writer.interface.writeAll(content);
    try file_writer.flush();
    try atomic.replace(global_init.io);
}

pub fn list_themes(allocator: std.mem.Allocator) ![]const []const u8 {
    var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const theme_directory = try get_theme_directory(&dir_buffer, null);
    var dir = std.Io.Dir.openDirAbsolute(global_init.io, theme_directory, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    defer dir.close(global_init.io);
    var result: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (try iter.next(global_init.io)) |entry| {
        switch (entry.kind) {
            .file, .sym_link => try result.append(allocator, try allocator.dupe(u8, std.fs.path.stem(entry.name))),
            else => continue,
        }
    }
    return result.toOwnedSlice(allocator);
}

pub fn get_config_dir(effective_var: ?*?[]const u8) ConfigDirError![]const u8 {
    return get_app_config_dir(application_name, effective_var);
}

pub const ConfigDirError = error{
    NoSpaceLeft,
    MakeConfigDirFailed,
    AppConfigDirUnavailable,
};

fn make_dir_error(path: []const u8, err: anytype) @TypeOf(err) {
    std.log.err("failed to create directory: '{s}'", .{path});
    return err;
}

fn create_dir_path(io: std.Io, path: []const u8) std.Io.Dir.CreateDirPathError!void {
    std.Io.Dir.cwd().createDirPath(io, path) catch |e| switch (e) {
        // createDirPath does not follow symlinks on the last component
        error.NotDir => if (!is_directory(path)) return e,
        else => return e,
    };
}

fn get_app_config_dir(appname: []const u8, effective_var_: ?*?[]const u8) ConfigDirError![]const u8 {
    const local = struct {
        var config_dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var config_dir: ?[]const u8 = null;
        var effective_var: ?[]const u8 = null;
    };
    const io = get_io();
    const environ = get_init().environ_map;
    const config_dir = if (local.config_dir) |dir|
        dir
    else if (get_flow_env(.CONFIG_DIR, &local.effective_var)) |dir| ret: {
        break :ret try std.fmt.bufPrint(&local.config_dir_buffer, "{s}", .{dir});
    } else if (environ.get("XDG_CONFIG_HOME")) |xdg| ret: {
        local.effective_var = "XDG_CONFIG_HOME";
        break :ret try std.fmt.bufPrint(&local.config_dir_buffer, "{s}{c}{s}", .{ xdg, sep, appname });
    } else if (environ.get("HOME")) |home| ret: {
        local.effective_var = "HOME";
        break :ret try std.fmt.bufPrint(&local.config_dir_buffer, "{s}{c}.config{c}{s}", .{ home, sep, sep, appname });
    } else if (builtin.os.tag == .windows) ret: {
        if (environ.get("APPDATA")) |appdata| {
            local.effective_var = "APPDATA";
            break :ret try std.fmt.bufPrint(&local.config_dir_buffer, "{s}{c}{s}", .{ appdata, sep, appname });
        } else return error.AppConfigDirUnavailable;
    } else return error.AppConfigDirUnavailable;

    local.config_dir = config_dir;
    if (effective_var_) |p| p.* = local.effective_var;

    create_dir_path(io, config_dir) catch
        return make_dir_error(config_dir, error.MakeConfigDirFailed);

    var keybind_dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    create_dir_path(io, try std.fmt.bufPrint(&keybind_dir_buffer, "{s}{c}{s}", .{ config_dir, sep, keybind_dir })) catch {};

    var theme_dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    create_dir_path(io, try std.fmt.bufPrint(&theme_dir_buffer, "{s}{c}{s}", .{ config_dir, sep, theme_dir })) catch {};

    return config_dir;
}

pub fn get_cache_dir(effective_var: ?*?[]const u8) ![]const u8 {
    return get_app_cache_dir(application_name, effective_var);
}

fn get_app_cache_dir(appname: []const u8, effective_var_: ?*?[]const u8) ![]const u8 {
    const local = struct {
        var cache_dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var cache_dir: ?[]const u8 = null;
        var effective_var: ?[]const u8 = null;
    };
    const io = get_io();
    const environ = get_init().environ_map;
    const cache_dir = if (local.cache_dir) |dir|
        dir
    else if (get_flow_env(.CACHE_DIR, &local.effective_var)) |dir| ret: {
        break :ret try std.fmt.bufPrint(&local.cache_dir_buffer, "{s}", .{dir});
    } else if (environ.get("XDG_CACHE_HOME")) |xdg| ret: {
        local.effective_var = "XDG_CACHE_HOME";
        break :ret try std.fmt.bufPrint(&local.cache_dir_buffer, "{s}{c}{s}", .{ xdg, sep, appname });
    } else if (environ.get("HOME")) |home| ret: {
        local.effective_var = "HOME";
        break :ret try std.fmt.bufPrint(&local.cache_dir_buffer, "{s}{c}.cache{c}{s}", .{ home, sep, sep, appname });
    } else if (builtin.os.tag == .windows) ret: {
        if (environ.get("APPDATA")) |appdata| {
            local.effective_var = "APPDATA";
            break :ret try std.fmt.bufPrint(&local.cache_dir_buffer, "{s}{c}{s}", .{ appdata, sep, appname });
        } else return error.AppCacheDirUnavailable;
    } else return error.AppCacheDirUnavailable;

    local.cache_dir = cache_dir;
    create_dir_path(io, cache_dir) catch |e| return make_dir_error(cache_dir, e);
    if (effective_var_) |p| p.* = local.effective_var;
    return cache_dir;
}

pub fn get_init() std.process.Init {
    if (!have_global_init) @panic("pre-init io call");
    return global_init;
}

pub fn get_io() std.Io {
    return get_init().io;
}

pub fn get_now() std.Io.Timestamp {
    return std.Io.Clock.real.now(get_io());
}

pub fn local_timezone(allocator: std.mem.Allocator) !zeit.timezone.TimeZone {
    const io = get_io();
    if (builtin.os.tag == .windows) return zeit.local(allocator, io, .{});
    const environ = get_init().environ_map;
    const tzdir = environ.get("TZDIR");
    const tz = environ.get("TZ") orelse return zeit.local(allocator, io, .{ .tzdir = tzdir });
    return zeit.local(allocator, io, .{ .tz = tz, .tzdir = tzdir }) catch |e| switch (e) {
        error.InvalidPosix => {
            var name_buf: [256]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, ":{s}", .{tz}) catch return e;
            return zeit.local(allocator, io, .{ .tz = name, .tzdir = tzdir });
        },
        else => e,
    };
}

pub fn default_screenshot_path(allocator: std.mem.Allocator, buf: []u8) ![]const u8 {
    const environ = get_init().environ_map;
    const home = environ.get("HOME") orelse environ.get("USERPROFILE") orelse return error.NoHomeDirectory;
    var tz = try local_timezone(allocator);
    defer tz.deinit();
    const now = zeit.instant(.{ .now = get_io() }, &tz).time();
    return std.fmt.bufPrint(buf, "{s}{c}screenshot-flow-{d}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}.png", .{
        home,
        sep,
        now.year,
        @backingInt(now.month),
        now.day,
        now.hour,
        now.minute,
        now.second,
    });
}

pub fn get_state_dir(effective_var: ?*?[]const u8) ![]const u8 {
    return get_app_state_dir(application_name, effective_var);
}

fn get_app_state_dir(appname: []const u8, effective_var_: ?*?[]const u8) ![]const u8 {
    const local = struct {
        var state_dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var state_dir: ?[]const u8 = null;
        var effective_var: ?[]const u8 = null;
    };
    const io = get_io();
    const environ = get_init().environ_map;
    const state_dir = if (local.state_dir) |dir|
        dir
    else if (get_flow_env(.STATE_DIR, &local.effective_var)) |dir| ret: {
        break :ret try std.fmt.bufPrint(&local.state_dir_buffer, "{s}", .{dir});
    } else if (environ.get("XDG_STATE_HOME")) |xdg| ret: {
        local.effective_var = "XDG_STATE_HOME";
        break :ret try std.fmt.bufPrint(&local.state_dir_buffer, "{s}{c}{s}", .{ xdg, sep, appname });
    } else if (environ.get("HOME")) |home| ret: {
        local.effective_var = "HOME";
        break :ret try std.fmt.bufPrint(&local.state_dir_buffer, "{s}{c}.local{c}state{c}{s}", .{ home, sep, sep, sep, appname });
    } else if (builtin.os.tag == .windows) ret: {
        if (environ.get("APPDATA")) |appdata| {
            local.effective_var = "APPDATA";
            break :ret try std.fmt.bufPrint(&local.state_dir_buffer, "{s}{c}{s}", .{ appdata, sep, appname });
        } else return error.AppCacheDirUnavailable;
    } else return error.AppCacheDirUnavailable;

    local.state_dir = state_dir;
    create_dir_path(io, state_dir) catch |e| return make_dir_error(state_dir, e);
    if (effective_var_) |p| p.* = local.effective_var;
    return state_dir;
}

fn get_app_config_file_name(appname: []const u8, comptime base_name: []const u8, buffer: []u8) ConfigDirError![]const u8 {
    return get_app_config_dir_file_name(appname, base_name, buffer);
}

fn get_app_config_dir_file_name(appname: []const u8, comptime config_file_name: []const u8, buffer: []u8) ConfigDirError![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}{c}{s}", .{ try get_app_config_dir(appname, null), sep, config_file_name });
}

pub fn get_config_file_name(T: type, buffer: []u8) ![]const u8 {
    return get_app_config_file_name(application_name, @typeName(T), buffer);
}

pub fn get_restore_file_name() ![]const u8 {
    const local = struct {
        var restore_file_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var restore_file: ?[]const u8 = null;
    };
    const restore_file_name = "restore";
    const restore_file = if (local.restore_file) |file|
        file
    else
        try std.fmt.bufPrint(&local.restore_file_buffer, "{s}{c}{s}", .{ try get_app_state_dir(application_name), sep, restore_file_name });
    local.restore_file = restore_file;
    return restore_file;
}

pub fn encode_path_to_filename(writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    for (path) |ch| {
        if (std.fs.path.isSep(ch))
            try writer.writeAll("__")
        else if (ch == ':')
            try writer.writeAll("___")
        else
            try writer.writeByte(ch);
    }
}

fn get_sessions_dir() ![]const u8 {
    const local = struct {
        var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var dir: ?[]const u8 = null;
    };
    if (local.dir) |dir| return dir;
    const dir = try std.fmt.bufPrint(&local.dir_buffer, "{s}{c}sessions", .{ try get_app_state_dir(application_name, null), sep });
    create_dir_path(get_io(), dir) catch |e| return make_dir_error(dir, e);
    local.dir = dir;
    return dir;
}

fn get_rc_socket_dir() ![]const u8 {
    const local = struct {
        var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var dir: ?[]const u8 = null;
    };
    if (local.dir) |dir| return dir;
    const dir = try std.fmt.bufPrint(&local.dir_buffer, "{s}{c}run", .{ try get_app_state_dir(application_name, null), sep });
    create_dir_path(get_io(), dir) catch |e| return make_dir_error(dir, e);
    local.dir = dir;
    return dir;
}

fn list_servers(allocator: std.mem.Allocator, stdout: *std.Io.Writer, stderr: *std.Io.Writer, output: ?RcClient.Output) !void {
    const io = get_io();
    const dir_path = try get_rc_socket_dir();
    var results: std.ArrayList(RcClient.Probe.Result) = .empty;
    var inodes: std.ArrayList(std.Io.File.INode) = .empty;
    defer {
        for (results.items) |*result| {
            result.deinit(allocator);
            allocator.free(result.path);
        }
        results.deinit(allocator);
        inodes.deinit(allocator);
    }

    {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.name, ".sock")) continue;
            const path = try std.fmt.allocPrintSentinel(allocator, "{s}{c}{s}", .{ dir_path, sep, entry.name }, 0);
            errdefer allocator.free(path);
            try inodes.append(allocator, entry.inode);
            try results.append(allocator, .{ .path = path });
        }
    }
    if (results.items.len == 0) return;

    {
        var ctx = try thespian.context.init(allocator, .{});
        defer ctx.deinit();
        var eh = thespian.make_exit_handler({}, print_exit_status);
        try RcClient.Probe.spawn(allocator, &ctx, &eh, results.items);
        ctx.run();
    }

    for (results.items, inodes.items) |result, inode| switch (result.state) {
        .live => {},
        .not_responding => try stderr.print("{s}: not responding\n", .{result.path}),
        .failed => if (is_stale_socket(io, result.path, inode)) {
            const environ = get_init().environ_map;
            if (environ.get(application_domain_prefix ++ "_NO_CLEANUP")) |_| {
                try stderr.print("found stale socket {s}\n", .{result.path});
            } else {
                try std.Io.Dir.deleteFileAbsolute(io, result.path);
                try stderr.print("removed stale socket {s}\n", .{result.path});
            }
        } else try stderr.print("{s}: {s}\n", .{ result.path, result.reason }),
    };

    var live: std.ArrayList(*const RcClient.Probe.Result) = .empty;
    defer live.deinit(allocator);
    var name_width: usize = 0;
    var version_width: usize = 0;
    var path_width: usize = 0;
    for (results.items) |*result| if (result.state == .live) {
        try live.append(allocator, result);
        name_width = @max(name_width, server_name(result.path).len);
        version_width = @max(version_width, std.mem.trimEnd(u8, result.version, "\n").len);
        path_width = @max(path_width, result.path.len);
    };
    std.mem.sort(*const RcClient.Probe.Result, live.items, {}, struct {
        fn less(_: void, l: *const RcClient.Probe.Result, r: *const RcClient.Probe.Result) bool {
            return std.mem.lessThan(u8, server_name(l.path), server_name(r.path));
        }
    }.less);
    for (live.items) |result| {
        const name = server_name(result.path);
        const version_ = std.mem.trimEnd(u8, result.version, "\n");
        if (output) |out| {
            try out.write(allocator, .{
                .name = name,
                .pid = result.pid,
                .version = version_,
                .socket = result.path,
                .projects = result.projects,
            });
        } else {
            try stdout.print("{s}", .{name});
            try stdout.splatByteAll(' ', name_width - name.len + 2);
            try stdout.print("{d: >7}  {s}", .{ @as(u64, @intCast(@max(result.pid, 0))), version_ });
            try stdout.splatByteAll(' ', version_width - version_.len + 2);
            try stdout.print("{s}", .{result.path});
            try stdout.splatByteAll(' ', path_width - result.path.len);
            for (result.projects) |project| try stdout.print("  {s}", .{project});
            try stdout.writeByte('\n');
        }
    }
}

fn server_name(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return base[0 .. base.len - ".sock".len];
}

fn is_stale_socket(io: std.Io, path: []const u8, inode: std.Io.File.INode) bool {
    const address = std.Io.net.UnixAddress.init(path) catch return false;
    if (address.connect(io)) |stream| {
        stream.close(io);
        return false;
    } else |e| if (e != error.ConnectionRefused) return false;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return stat.inode == inode;
}

fn get_rc_socket_path(server: ?[]const u8, buf: []u8) !?[]const u8 {
    const name = server orelse
        return try std.fmt.bufPrint(buf, "{s}{c}flow-{d}.sock", .{ try get_rc_socket_dir(), sep, get_pid() });
    if (std.mem.eql(u8, name, "disable")) return null;
    return try resolve_rc_socket_name(name, buf);
}

pub const FlowEnv = enum {
    CONFIG_DIR,
    CACHE_DIR,
    STATE_DIR,
    KEYS_DIR,
    THEMES_DIR,
    SOCKET,
    TERMINAL,
    pub fn names(value: @This()) struct { long: []const u8, short: []const u8 } {
        return switch (value) {
            inline else => |tag| .{
                .long = application_domain_prefix ++ "_" ++ @tagName(tag),
                .short = application_variable_prefix ++ "_" ++ @tagName(tag),
            },
        };
    }
    fn preserved_on_restart(value: @This()) bool {
        return switch (value) {
            .CONFIG_DIR, .CACHE_DIR, .STATE_DIR, .KEYS_DIR, .THEMES_DIR => true,
            .SOCKET, .TERMINAL => false,
        };
    }
};

var export_long_form_names: bool = false;

fn init_export_long_form_names() void {
    const environ = get_init().environ_map;
    inline for (comptime std.enums.values(FlowEnv)) |value| {
        if (environ.get(value.names().long)) |_| {
            export_long_form_names = true;
            return;
        }
    }
}

pub fn get_flow_env(value: FlowEnv, effective_var: ?*?[]const u8) ?[]const u8 {
    const environ = get_init().environ_map;
    const name = value.names();
    return if (environ.get(name.long)) |env| ret: {
        if (effective_var) |p| p.* = name.long;
        break :ret env;
    } else if (environ.get(name.short)) |env| ret: {
        if (effective_var) |p| p.* = name.short;
        break :ret env;
    } else null;
}

pub fn get_flow_env_export_name(value: FlowEnv) []const u8 {
    const name = value.names();
    return if (export_long_form_names) name.long else name.short;
}

pub fn parse_flow_env_name(name: []const u8) ?FlowEnv {
    const long_prefix = application_domain_prefix ++ "_";
    const short_prefix = application_variable_prefix ++ "_";
    const tag = if (std.mem.startsWith(u8, name, long_prefix))
        name[long_prefix.len..]
    else if (std.mem.startsWith(u8, name, short_prefix))
        name[short_prefix.len..]
    else
        return null;
    return std.meta.stringToEnum(FlowEnv, tag);
}

fn get_flow_terminal(connect_path: []const u8) ?u64 {
    const socket = get_flow_env(.SOCKET, null) orelse return null;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const socket_path = resolve_rc_socket_name(socket, &buf) catch return null;
    if (!std.mem.eql(u8, socket_path, connect_path)) return null;
    return std.fmt.parseInt(u64, get_flow_env(.TERMINAL, null) orelse return null, 10) catch null;
}

fn resolve_rc_socket_name(name: []const u8, buf: []u8) ![]const u8 {
    if (std.fs.path.isAbsolute(name)) return name;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidServerName;
    for (name) |ch| if (std.fs.path.isSep(ch)) return error.InvalidServerName;
    return try std.fmt.bufPrint(buf, "{s}{c}{s}.sock", .{ try get_rc_socket_dir(), sep, name });
}

pub fn get_session_file_name(allocator: std.mem.Allocator, project_dir: []const u8) ![]const u8 {
    var stream: std.Io.Writer.Allocating = .init(allocator);
    errdefer stream.deinit();
    const writer = &stream.writer;
    try writer.writeAll(try get_sessions_dir());
    try writer.writeByte(sep);
    try encode_path_to_filename(writer, project_dir);
    return stream.toOwnedSlice();
}

fn get_runtime_dir(effective_var_: ?*?[]const u8) ![]const u8 {
    const local = struct {
        var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
        var dir: ?[]const u8 = null;
        var effective_var: ?[]const u8 = null;
    };
    if (local.dir) |dir| {
        if (effective_var_) |p| p.* = local.effective_var;
        return dir;
    }
    const environ = get_init().environ_map;
    const dir = if (environ.get("XDG_RUNTIME_DIR")) |xdg| ret: {
        break :ret try std.fmt.bufPrint(&local.dir_buffer, "{s}{c}{s}", .{ xdg, sep, application_name });
    } else try get_app_state_dir(application_name, &local.effective_var);
    create_dir_path(get_io(), dir) catch |e| return make_dir_error(dir, e);
    local.dir = dir;
    if (effective_var_) |p| p.* = local.effective_var;
    return dir;
}

pub fn get_pid() i32 {
    return switch (builtin.os.tag) {
        .windows => @intCast(std.os.windows.GetCurrentProcessId()),
        else => std.c.getpid(),
    };
}

pub fn get_restart_session_file_name(allocator: std.mem.Allocator) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}{c}restart-{d}", .{ try get_runtime_dir(null), sep, get_pid() }, 0);
}

fn pending_restart_session_file() ?[:0]const u8 {
    return get_restart_session_file_name(get_init().gpa) catch null;
}

const keybind_dir = "keys";

pub fn get_keybind_namespaces_directory(buffer: []u8, effective_var: ?*?[]const u8) ![]const u8 {
    if (get_flow_env(.KEYS_DIR, effective_var)) |dir| {
        return try std.fmt.bufPrint(buffer, "{s}", .{dir});
    }
    return try std.fmt.bufPrint(buffer, "{s}{c}{s}", .{ try get_app_config_dir(application_name, effective_var), sep, keybind_dir });
}

pub fn get_keybind_namespace_file_name(namespace_name: []const u8, buffer: []u8) ![]const u8 {
    var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const dir = try get_keybind_namespaces_directory(&dir_buffer, null);
    return try std.fmt.bufPrint(buffer, "{s}{c}{s}.json", .{ dir, sep, namespace_name });
}

const theme_dir = "themes";

pub fn get_theme_directory(buffer: []u8, effective_var: ?*?[]const u8) ![]const u8 {
    if (get_flow_env(.THEMES_DIR, effective_var)) |dir| {
        return try std.fmt.bufPrint(buffer, "{s}", .{dir});
    }
    return try std.fmt.bufPrint(buffer, "{s}{c}{s}", .{ try get_app_config_dir(application_name, effective_var), sep, theme_dir });
}

pub fn get_theme_file_name(theme_name: []const u8, buffer: []u8) ![]const u8 {
    var dir_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const dir = try get_theme_directory(&dir_buffer, null);
    return try std.fmt.bufPrint(buffer, "{s}{c}{s}.json", .{ dir, sep, theme_name });
}

fn resolve_executable(executable: [:0]const u8) [:0]const u8 {
    return bin_path.resolve_executable(get_init().gpa, executable);
}

fn current_argv0() [:0]const u8 {
    if (builtin.os.tag == .windows) {
        var iter = std.process.Args.Iterator.initAllocator(get_init().minimal.args, std.heap.c_allocator) catch return "flow";
        return iter.next() orelse "flow";
    }
    return std.mem.span(get_init().minimal.args.vector[0]);
}

fn flow_gui_executable(gpa: std.mem.Allocator) ?[:0]const u8 {
    const name = if (builtin.os.tag == .windows) "flow-gui.exe" else "flow-gui";
    // prefer flow-gui in the same path as flow, fall back to PATH
    var self_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self: []const u8 = if (std.process.executablePath(get_io(), &self_buf)) |len|
        self_buf[0..len]
    else |_|
        resolve_executable(current_argv0());
    if (std.fs.path.dirname(self)) |dir| {
        const candidate = std.fs.path.joinZ(gpa, &.{ dir, name }) catch @panic("OOM");
        if (bin_path.can_execute(gpa, candidate)) return candidate;
        gpa.free(candidate);
    }
    if (bin_path.can_execute(gpa, "flow-gui")) return resolve_executable("flow-gui");
    return null;
}

fn launch_gui() noreturn {
    const gpa = get_init().gpa;
    const flow_gui = flow_gui_executable(gpa) orelse
        fatal("flow-gui not found. Is the GUI build installed and in your PATH?", .{});
    if (builtin.os.tag == .windows) return launch_gui_win32(flow_gui, gpa);

    const vector = get_init().minimal.args.vector;
    const argv = gpa.allocSentinel(?[*:0]const u8, vector.len, null) catch @panic("OOM");
    argv[0] = flow_gui.ptr;
    for (1..vector.len) |i| argv[i] = vector[i];
    const ret = std.c.execve(flow_gui, @ptrCast(argv.ptr), @ptrCast(get_init().minimal.environ.block.slice.ptr));
    fatal("failed to execute {s}: E{t}", .{ flow_gui, std.posix.errno(ret) });
}

fn launch_gui_win32(flow_gui: [:0]const u8, gpa: std.mem.Allocator) noreturn {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(gpa, flow_gui) catch @panic("OOM");
    var iter = std.process.Args.Iterator.initAllocator(get_init().minimal.args, gpa) catch |e|
        fatal("failed to read arguments: {s}", .{@errorName(e)});
    _ = iter.next(); // skip argv0
    while (iter.next()) |arg| argv.append(gpa, arg) catch @panic("OOM");

    var child = std.process.spawn(get_io(), .{
        .argv = argv.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |e| fatal("failed to launch {s}: {s}", .{ flow_gui, @errorName(e) });
    const term = child.wait(get_io()) catch |e| fatal("failed to wait for {s}: {s}", .{ flow_gui, @errorName(e) });
    switch (term) {
        .exited => |code| exit(code),
        else => exit(1),
    }
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(get_init().io, &buf);
    w.interface.print(fmt ++ "\n", args) catch {};
    w.flush() catch {};
    exit(1);
}

fn restart() noreturn {
    if (builtin.os.tag == .windows) return restart_win32();
    const executable = resolve_executable(std.mem.span(get_init().minimal.args.vector[0]));
    const environ: [*:null]const ?[*:0]const u8 = @ptrCast(get_init().minimal.environ.block.slice.ptr);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.append(get_init().gpa, executable) catch restart_failed(-1);
    append_restart_args(&argv) catch restart_failed(-1);
    restart_failed(std.c.execve(executable, @ptrCast(argv.items.ptr), environ));
}

fn restart_with_sudo() noreturn {
    if (builtin.os.tag == .windows) return restart_win32();
    if (build_options.gui) switch (builtin.os.tag) {
        .windows, .macos => {},
        else => return restart_with_pkexec(),
    };

    const sudo_executable = resolve_executable("sudo");
    const flow_executable = resolve_executable(std.mem.span(get_init().minimal.args.vector[0]));
    const environ: [*:null]const ?[*:0]const u8 = @ptrCast(get_init().minimal.environ.block.slice.ptr);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.appendSlice(get_init().gpa, &.{ sudo_executable, "--preserve-env", flow_executable }) catch restart_failed(-1);
    append_restart_args(&argv) catch restart_failed(-1);
    restart_failed(std.c.execve(sudo_executable, @ptrCast(argv.items.ptr), environ));
}

fn restart_with_pkexec() noreturn {
    const allocator = get_init().gpa;
    const pkexec_executable = resolve_executable("pkexec");
    const env_executable = resolve_executable("env");
    const flow_executable = resolve_executable(std.mem.span(get_init().minimal.args.vector[0]));

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.appendSlice(allocator, &.{ pkexec_executable.ptr, "--keep-cwd", env_executable.ptr }) catch
        restart_failed(-1);
    for (preserved_gui_environment) |name| append_environment_value(&argv, name);
    append_xauthority(&argv);
    argv.append(allocator, flow_executable.ptr) catch restart_failed(-1);
    append_restart_args(&argv) catch restart_failed(-1);

    const environ: [*:null]const ?[*:0]const u8 = @ptrCast(get_init().minimal.environ.block.slice.ptr);
    restart_failed(std.c.execve(pkexec_executable, @ptrCast(argv.items.ptr), environ));
}

const preserved_gui_environment = [_][]const u8{
    "HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
} ++ preserved_flow_environment ++ [_][]const u8{
    "WAYLAND_DISPLAY",
    "XDG_RUNTIME_DIR",
    "DISPLAY",
};

const preserved_flow_environment = blk: {
    var names: []const []const u8 = &.{};
    for (std.enums.values(FlowEnv)) |value| if (value.preserved_on_restart()) {
        const name = value.names();
        names = names ++ &[_][]const u8{ name.long, name.short };
    };
    break :blk names[0..names.len].*;
};

fn append_environment_value(argv: *std.ArrayList(?[*:0]const u8), name: []const u8) void {
    const allocator = get_init().gpa;
    const value = get_init().environ_map.get(name) orelse return;
    const assignment = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ name, value }, 0) catch return;
    argv.append(allocator, assignment.ptr) catch {};
}

fn append_xauthority(argv: *std.ArrayList(?[*:0]const u8)) void {
    const allocator = get_init().gpa;
    if (get_init().environ_map.get("XAUTHORITY")) |_| return append_environment_value(argv, "XAUTHORITY");
    const home = get_init().environ_map.get("HOME") orelse return;
    const assignment = std.fmt.allocPrintSentinel(allocator, "XAUTHORITY={s}{c}.Xauthority", .{ home, sep }, 0) catch return;
    argv.append(allocator, assignment.ptr) catch {};
}

fn restart_win32() noreturn {
    const argv0 = blk: {
        const a = std.heap.c_allocator;
        var iter = std.process.Args.Iterator.initAllocator(get_init().minimal.args, a) catch break :blk "flow";
        break :blk iter.next() orelse "flow";
    };

    if (!build_options.gui) return restart_manual();
    const executable = resolve_executable(argv0);
    const a = std.heap.c_allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, executable) catch std.os.windows.ntdll.RtlExitUserProcess(1);
    if (pending_restart_session_file()) |path|
        argv.appendSlice(a, &.{ "--restore-session-file", path, "--remove-session-file" }) catch
            std.os.windows.ntdll.RtlExitUserProcess(1)
    else
        argv.append(a, "--restore-session") catch std.os.windows.ntdll.RtlExitUserProcess(1);
    for (restart_args) |arg| argv.append(a, arg) catch std.os.windows.ntdll.RtlExitUserProcess(1);
    const spawned = std.process.spawn(get_io(), .{
        .argv = argv.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    _ = spawned catch {
        std.os.windows.ntdll.RtlExitUserProcess(1);
    };
    std.os.windows.ntdll.RtlExitUserProcess(0);
}

/// macos apps started from the gui have ppid 1 and no cwd
fn macos_desktop_launch() void {
    if (std.c.getppid() != 1) return;
    macos_desktop_launch_cwd_home();
    macos_login_environment.exec(global_init);
}

fn macos_desktop_launch_cwd_home() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(global_init.io, ".", &buf) catch return;
    if (!std.mem.eql(u8, buf[0..len], "/")) return;
    const home = global_init.environ_map.get("HOME") orelse return;
    std.process.setCurrentPath(global_init.io, home) catch {};
}

/// Returns true if a parent console was adopted
fn attach_parent_console() bool {
    if (builtin.os.tag == .windows) return attach_parent_console_win32();
    return false;
}

fn attach_parent_console_win32() bool {
    const w = std.os.windows;
    const ATTACH_PARENT_PROCESS: w.DWORD = 0xFFFFFFFF;
    const CP_UTF8: w.DWORD = 65001;
    if (!win32.AttachConsole(ATTACH_PARENT_PROCESS).toBool()) return false; // no parent console

    // Point any std stream that isn't already redirected at the console.
    const STD_INPUT_HANDLE: w.DWORD = 0xFFFFFFF6; // -10
    const STD_OUTPUT_HANDLE: w.DWORD = 0xFFFFFFF5; // -11
    const STD_ERROR_HANDLE: w.DWORD = 0xFFFFFFF4; // -12
    reopen_std_handle_win32(STD_OUTPUT_HANDLE, std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"));
    reopen_std_handle_win32(STD_ERROR_HANDLE, std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"));
    reopen_std_handle_win32(STD_INPUT_HANDLE, std.unicode.utf8ToUtf16LeStringLiteral("CONIN$"));
    _ = win32.SetConsoleOutputCP(CP_UTF8);
    return true;
}

fn reopen_std_handle_win32(which: std.os.windows.DWORD, name: [*:0]const u16) void {
    const w = std.os.windows;
    const FILE_TYPE_DISK: w.DWORD = 0x0001;
    const FILE_TYPE_CHAR: w.DWORD = 0x0002;
    const FILE_TYPE_PIPE: w.DWORD = 0x0003;
    const GENERIC_READ: w.DWORD = 0x80000000;
    const GENERIC_WRITE: w.DWORD = 0x40000000;
    const FILE_SHARE_READ: w.DWORD = 0x0001;
    const FILE_SHARE_WRITE: w.DWORD = 0x0002;
    const OPEN_EXISTING: w.DWORD = 3;

    // Leave a stream that is already connected to something alone.
    if (win32.GetStdHandle(which)) |cur| {
        if (cur != w.INVALID_HANDLE_VALUE) switch (win32.GetFileType(cur)) {
            FILE_TYPE_DISK, FILE_TYPE_PIPE, FILE_TYPE_CHAR => return,
            else => {},
        };
    }
    const h = win32.CreateFileW(name, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
    if (h == w.INVALID_HANDLE_VALUE) return;
    _ = win32.SetStdHandle(which, h);
}

const win32 = struct {
    const w = std.os.windows;
    extern "kernel32" fn AttachConsole(dwProcessId: w.DWORD) callconv(.winapi) w.BOOL;
    extern "kernel32" fn GetStdHandle(nStdHandle: w.DWORD) callconv(.winapi) ?w.HANDLE;
    extern "kernel32" fn SetStdHandle(nStdHandle: w.DWORD, hHandle: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn GetFileType(hFile: w.HANDLE) callconv(.winapi) w.DWORD;
    extern "kernel32" fn CreateFileW(lpFileName: w.LPCWSTR, dwDesiredAccess: w.DWORD, dwShareMode: w.DWORD, lpSecurityAttributes: ?*anyopaque, dwCreationDisposition: w.DWORD, dwFlagsAndAttributes: w.DWORD, hTemplateFile: ?w.HANDLE) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn SetConsoleOutputCP(wCodePageID: w.DWORD) callconv(.winapi) w.BOOL;
};

fn restart_manual() noreturn {
    const argv0 =
        if (builtin.os.tag == .windows) blk: {
            const a = std.heap.c_allocator;
            var iter = std.process.Args.Iterator.initAllocator(get_init().minimal.args, a) catch break :blk "flow";
            break :blk iter.next() orelse "flow";
        } else std.mem.span(get_init().minimal.args.vector[0]);
    const executable = resolve_executable(argv0);

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(global_init.io, &stderr_buffer);
    stderr_writer.interface.print(
        \\
        \\ Manual restart required. Run:
        \\ > {s} --restore-session
        \\ to restart now.
        \\
        \\
    , .{executable}) catch {};
    stderr_writer.flush() catch {};
    exit(234);
}

fn restart_failed(ret: c_int) noreturn {
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(global_init.io, &stderr_buffer);
    stderr_writer.interface.print("\nRestart failed: E{t}\n", .{std.posix.errno(ret)}) catch {};
    stderr_writer.interface.print(
        \\
        \\ To restart manually run:
        \\ > {s} --restore-session
        \\
        \\
    , .{resolve_executable(std.mem.span(get_init().minimal.args.vector[0]))}) catch {};
    stderr_writer.flush() catch {};
    exit(234);
}

fn real_dir_path(path: []const u8, buf: []u8) []const u8 {
    const len = std.Io.Dir.cwd().realPathFile(global_init.io, path, buf) catch |e| {
        std.debug.print("invalid directory '{s}': {t}\n", .{ path, e });
        exit(1);
    };
    return buf[0..len];
}

pub fn is_directory(rel_path: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(global_init.io, rel_path, &path_buf) catch return false;
    const abs_path = path_buf[0..len];
    var dir = std.Io.Dir.openDirAbsolute(global_init.io, abs_path, .{}) catch return false;
    dir.close(global_init.io);
    return true;
}

pub fn is_file(rel_path: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(global_init.io, rel_path, &path_buf) catch return false;
    const abs_path = path_buf[0..len];
    var file = std.Io.Dir.openFileAbsolute(global_init.io, abs_path, .{ .mode = .read_only }) catch return false;
    defer file.close(global_init.io);
    return true;
}

pub fn shorten_path(buf: []u8, path: []const u8, removed_prefix: *usize, max_len: usize) []const u8 {
    removed_prefix.* = 0;
    if (path.len <= max_len) return path;
    const ellipsis = "…";
    const prefix = path.len - max_len;
    defer removed_prefix.* = prefix - 1;
    @memcpy(buf[0..ellipsis.len], ellipsis);
    @memcpy(buf[ellipsis.len .. max_len + ellipsis.len], path[prefix..]);
    return buf[0 .. max_len + ellipsis.len];
}
