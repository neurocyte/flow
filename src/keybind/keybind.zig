const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const builtin = @import("builtin");
const root = @import("soft_root").root;

const input = @import("input");
const command = @import("command");
const SessionContext = @import("SessionContext");
const EventHandler = @import("EventHandler");
const KeyEvent = input.KeyEvent;
pub const CursorShape = @import("config").CursorShape;
pub const KeybindMode = @import("config").KeybindMode;
pub const KeybindUi = @import("config").KeybindUi;

const log = std.log.scoped(.keybind);

const parse_flow = @import("parse_flow.zig");
const parse_vim = @import("parse_vim.zig");

const builtin_keybinds = std.StaticStringMap([]const u8).initComptime(.{
    .{ "flow", @embedFile("builtin/flow.json") },
    .{ "vim", @embedFile("builtin/vim.json") },
    .{ "helix", @embedFile("builtin/helix.json") },
    .{ "emacs", @embedFile("builtin/emacs.json") },
});

const Commands = command.Collection(struct {
    pub const Target = void;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn add_integer_argument_digit(_: *void, ctx: Ctx) Result {
        var digit: usize = undefined;
        if (!try ctx.args.match(.{tp.extract(&digit)}))
            return error.InvalidIntegerParameterArgument;
        if (digit > 9)
            return error.InvalidIntegerParameterDigit;
        state().integer_argument = if (state().integer_argument) |x| x * 10 + digit else digit;
    }
    pub const add_integer_argument_digit_meta: Meta = .{
        .description = "Add integer argument",
        .arguments = &.{.integer},
    };
});

pub const FilterOptions = struct {
    os: std.Target.Os.Tag = builtin.os.tag,
    ui: KeybindUi = .tui,
};

pub fn set_match_events(enable: bool) void {
    state().enable_match_events = enable;
    state().enable_insert_events = enable;
}

pub fn set_filter_options(options: FilterOptions) void {
    state().filter_options = options;
}

pub fn init(mode_flag_: KeybindMode) !void {
    state().mode_flag = mode_flag_;
    var v: void = {};
    try state().commands.init(&v);
}

pub fn mode(mode_name: []const u8, allocator: std.mem.Allocator, opts: anytype) !Mode {
    return Handler.create(mode_name, allocator, opts) catch |e| switch (e) {
        error.NotFound => return error.Stop,
        else => return e,
    };
}

pub const default_mode = "normal";
pub const default_namespace = "flow";

const Handler = struct {
    allocator: std.mem.Allocator,
    bindings: *const BindingSet,

    fn create(mode_name: []const u8, allocator: std.mem.Allocator, opts: anytype) !Mode {
        const self = try allocator.create(@This());
        errdefer allocator.destroy(self);
        const insert_command = if (@hasField(@TypeOf(opts), "insert_command"))
            opts.insert_command
        else
            "insert_chars";
        const bindings = try get_mode_binding_set(mode_name, insert_command);
        self.* = .{
            .allocator = allocator,
            .bindings = bindings,
        };
        return .{
            .allocator = allocator,
            .input_handler = EventHandler.to_owned(self),
            .bindings = bindings,
            .mode = try allocator.dupe(u8, mode_name),
            .name = self.bindings.name,
            .line_numbers = self.bindings.line_numbers,
            .cursor_shape = self.bindings.cursor_shape,
            .min_selection_chars = self.bindings.min_selection_chars,
            .mouse = self.bindings.mouse,
            .focus_selection = self.bindings.focus_selection,
            .init_command = self.bindings.init_command,
            .deinit_command = self.bindings.deinit_command,
            .insert_command = try allocator.dupe(u8, insert_command),
        };
    }
    fn replace(mode_: *Mode, mode_name: []const u8, allocator: std.mem.Allocator) !void {
        const self = try allocator.create(@This());
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .bindings = try get_mode_binding_set(mode_name, mode_.insert_command),
        };

        if (mode_.deinit_command) |deinit_command| deinit_command.execute_const();
        if (mode_.input_handler) |ih| ih.deinit();
        mode_.allocator.free(mode_.mode);
        mode_.mode = try allocator.dupe(u8, mode_name);
        mode_.allocator = allocator;

        mode_.input_handler = EventHandler.to_owned(self);
        mode_.name = self.bindings.name;
        mode_.line_numbers = self.bindings.line_numbers;
        mode_.cursor_shape = self.bindings.cursor_shape;
        mode_.min_selection_chars = self.bindings.min_selection_chars;
        mode_.mouse = self.bindings.mouse;
        mode_.focus_selection = self.bindings.focus_selection;
        mode_.init_command = self.bindings.init_command;
        mode_.deinit_command = self.bindings.deinit_command;
        if (mode_.init_command) |init_command| init_command.execute_const();
    }
    pub fn deinit(self: *@This()) void {
        self.allocator.destroy(self);
    }
    pub fn receive(self: *@This(), from: tp.pid_ref, m: tp.message) error{Exit}!bool {
        return self.bindings.receive(from, m);
    }
};

pub const MouseCommands = struct {
    click: ?[]const u8 = null,
    double_click: ?[]const u8 = null,
    triple_click: ?[]const u8 = null,
    drag: ?[]const u8 = null,
};

pub const Mode = struct {
    allocator: std.mem.Allocator,
    input_handler: ?EventHandler,
    event_handler: ?EventHandler = null,

    mode: []const u8,
    name: []const u8 = "",
    line_numbers: LineNumbers = .inherit,
    bindings: *const BindingSet,
    cursor_shape: ?CursorShape = null,
    min_selection_chars: ?usize = null,
    mouse: MouseCommands = .{},
    focus_selection: ?[]const u8 = null,
    init_command: ?Command = null,
    deinit_command: ?Command = null,
    initialized: bool = false,
    insert_command: []const u8,

    pub fn keybind_hints(self: *const Mode) *const KeybindHints {
        return self.bindings.hints();
    }

    pub fn run_init(self: *Mode) void {
        if (self.initialized) return;
        self.initialized = true;
        clear_integer_argument();
        if (self.init_command) |init_command| init_command.execute_const();
    }

    pub fn replace(self: *Mode, mode_name: []const u8, allocator: std.mem.Allocator) !void {
        Handler.replace(self, mode_name, allocator) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => return e,
        };
    }

    pub fn deinit(self: *Mode) void {
        if (self.deinit_command) |deinit_command| deinit_command.execute_const();
        if (self.event_handler) |eh| eh.deinit();
        if (self.input_handler) |ih| ih.deinit();
        self.allocator.free(self.insert_command);
        self.allocator.free(self.mode);

        self.deinit_command = null;
        self.event_handler = null;
        self.input_handler = null;
        self.mode = &.{};

        self.name = "";
        self.line_numbers = .inherit;
        self.cursor_shape = null;
        self.min_selection_chars = null;
        self.mouse = .{};
        self.focus_selection = null;
        self.init_command = null;
        self.deinit_command = null;
        self.initialized = false;
    }

    pub fn current_bindings(self: *const Mode, allocator: std.mem.Allocator, select_mode: SelectMode) error{OutOfMemory}![]const Binding {
        const bindings = try self.bindings.get_bindings(allocator, select_mode, .all);
        if (!self.bindings.global_bindings) return bindings;
        return with_global_bindings(allocator, bindings, null, select_mode);
    }

    pub fn current_mode_bindings(self: *const Mode, allocator: std.mem.Allocator, select_mode: SelectMode) error{OutOfMemory}![]const Binding {
        return self.bindings.get_bindings(allocator, select_mode, .mode);
    }

    pub fn current_key_event_sequence_bindings(self: *const Mode, allocator: std.mem.Allocator, select_mode: SelectMode) error{OutOfMemory}![]const Binding {
        if (state().current_sequence.items.len == 0) return &.{};
        const bindings = try self.bindings.get_matches_for_key_event_sequence(allocator, state().current_sequence.items, select_mode);
        if (!self.bindings.global_bindings) return bindings;
        return with_global_bindings(allocator, bindings, state().current_sequence.items, select_mode);
    }
};

const NamespaceMap = std.StringHashMapUnmanaged(Namespace);

pub fn get_namespaces(allocator: std.mem.Allocator) ![]const []const u8 {
    const namespaces = try root.list_keybind_namespaces(allocator);
    defer {
        for (namespaces) |namespace| allocator.free(namespace);
        allocator.free(namespaces);
    }
    var result: std.ArrayList([]const u8) = .empty;
    try result.append(allocator, try allocator.dupe(u8, "flow"));
    try result.append(allocator, try allocator.dupe(u8, "emacs"));
    try result.append(allocator, try allocator.dupe(u8, "vim"));
    try result.append(allocator, try allocator.dupe(u8, "helix"));
    for (namespaces) |namespace| {
        var exists = false;
        for (result.items) |existing|
            if (std.mem.eql(u8, namespace, existing)) {
                exists = true;
                break;
            };
        if (!exists)
            try result.append(allocator, try allocator.dupe(u8, namespace));
    }
    return result.toOwnedSlice(allocator);
}

pub fn get_namespace() []const u8 {
    return current_namespace().name;
}

pub fn current_namespace() *const Namespace {
    return state().current_namespace orelse @panic("no keybind namespace set");
}

fn get_or_load_namespace(namespace_name: []const u8) LoadError!*const Namespace {
    const allocator = namespace_allocator();
    return state().namespaces.getPtr(namespace_name) orelse blk: {
        const namespace = try Namespace.load(allocator, namespace_name);
        const result = try state().namespaces.getOrPut(allocator, try allocator.dupe(u8, namespace_name));
        std.debug.assert(result.found_existing == false);
        result.value_ptr.* = namespace;
        break :blk result.value_ptr;
    };
}

fn get_or_load_builtin_namespace(namespace_name: []const u8) LoadError!*const Namespace {
    const allocator = namespace_allocator();
    return state().builtin_namespaces.getPtr(namespace_name) orelse blk: {
        const namespace = try Namespace.load_builtin(allocator, namespace_name);
        const result = try state().builtin_namespaces.getOrPut(allocator, try allocator.dupe(u8, namespace_name));
        std.debug.assert(result.found_existing == false);
        result.value_ptr.* = namespace;
        break :blk result.value_ptr;
    };
}

pub fn set_namespace(namespace_name: []const u8) LoadError!void {
    const new_namespace = try get_or_load_namespace(namespace_name);
    if (state().current_namespace) |old_namespace|
        if (old_namespace.deinit_command) |deinit_command|
            deinit_command.execute_const();
    state().current_namespace = new_namespace;
    if (new_namespace.init_command) |init_command|
        init_command.execute_const();
}

fn get_mode_binding_set(mode_name: []const u8, insert_command: []const u8) LoadError!*const BindingSet {
    const namespace = current_namespace();
    var binding_set = namespace.get_mode(mode_name) orelse try get_builtin_mode(namespace, mode_name) orelse {
        log.err("ERROR: mode not found: {s}", .{mode_name});
        var iter = namespace.modes.iterator();
        while (iter.next()) |entry| log.info("available modes: {s}", .{entry.key_ptr.*});
        return error.NotFound;
    };
    binding_set.set_insert_command(insert_command);
    return binding_set;
}

fn get_builtin_mode(namespace: *const Namespace, mode_name: []const u8) LoadError!?*BindingSet {
    const builtin_namespace = get_or_load_builtin_namespace(namespace.name) catch |e| switch (e) {
        error.NotFound => try get_or_load_builtin_namespace(default_namespace),
        else => return e,
    };
    const builtin_mode = builtin_namespace.modes.getEntry(mode_name) orelse return null;
    const reported = try state().missing_modes.getOrPut(state_allocator(), builtin_mode.key_ptr.*);
    if (!reported.found_existing)
        log.err("mode '{s}' is missing in keybindings '{s}', using the builtin mode", .{ mode_name, namespace.name });
    return builtin_mode.value_ptr;
}

pub const LoadFailure = struct {
    file_path: []const u8,
    location: Location,
    err: LoadError,

    pub const Location = struct {
        line: usize = 1,
        column: usize = 1,
    };
};

fn add_load_failure(namespace_name: []const u8, location: LoadFailure.Location, err: LoadError) void {
    var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_path = root.get_keybind_namespace_file_name(namespace_name, &file_path_buf) catch namespace_name;
    const allocator = state_allocator();
    const file_path_ = allocator.dupe(u8, file_path) catch return;
    state().load_failures.append(allocator, .{ .file_path = file_path_, .location = location, .err = err }) catch
        allocator.free(file_path_);
}

pub fn load_failures() []const LoadFailure {
    return state().load_failures.items;
}

pub fn clear_load_failures() void {
    for (state().load_failures.items) |failure| state_allocator().free(failure.file_path);
    state().load_failures.clearRetainingCapacity();
}

pub const LoadError = (error{ NotFound, NotAnObject, WriteFailed } || std.json.ParseError(std.json.Scanner) || parse_flow.ParseError || parse_vim.ParseError || std.json.ParseFromValueError);

///A collection of modes that represent a switchable editor emulation
const Namespace = struct {
    name: []const u8,
    file_path: []const u8 = "",
    fallback: ?*const Namespace = null,
    no_defaults: bool = false,
    inherit_settings: bool = false,
    modes: std.StringHashMapUnmanaged(BindingSet),

    init_command: ?Command = null,
    deinit_command: ?Command = null,

    toggle_hints_text: []const u8 = "toggle_keybind_hints command",
    scroll_hints_text: []const u8 = "scroll_keybind_hints command",
    toggle_hints_key: []const u8 = "",
    scroll_hints_key: []const u8 = "",
    toggle_details_hints_key: []const u8 = "",

    const builtin_inherit_marker = "<<builtin>>";

    fn load(allocator: std.mem.Allocator, namespace_name: []const u8) LoadError!Namespace {
        if (root.read_keybind_namespace(allocator, namespace_name)) |json_string| {
            defer allocator.free(json_string);
            var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const file_path = root.get_keybind_namespace_file_name(namespace_name, &file_path_buf) catch namespace_name;
            var location: LoadFailure.Location = .{};
            if (load_parsed(allocator, namespace_name, file_path, json_string, false, &location)) |namespace|
                return namespace
            else |e|
                add_load_failure(namespace_name, location, e);
        }
        return load_builtin_as(allocator, namespace_name, false);
    }

    fn load_builtin(allocator: std.mem.Allocator, namespace_name: []const u8) LoadError!Namespace {
        return load_builtin_as(allocator, namespace_name, true);
    }

    fn load_builtin_as(allocator: std.mem.Allocator, namespace_name: []const u8, is_builtin: bool) LoadError!Namespace {
        const json_string = builtin_keybinds.get(namespace_name) orelse return error.NotFound;
        var file_path_buf: [256]u8 = undefined;
        const file_path = std.fmt.bufPrint(&file_path_buf, "builtin/{s}.json", .{namespace_name}) catch namespace_name;
        return load_parsed(allocator, namespace_name, file_path, json_string, is_builtin, null);
    }

    fn load_parsed(allocator: std.mem.Allocator, namespace_name: []const u8, file_path: []const u8, json_string: []const u8, is_builtin: bool, location: ?*LoadFailure.Location) LoadError!Namespace {
        var scanner: std.json.Scanner = .initCompleteInput(allocator, json_string);
        defer scanner.deinit();
        var diagnostics: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&diagnostics);
        const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |e| {
            if (location) |loc| loc.* = .{ .line = @intCast(diagnostics.getLine()), .column = @intCast(diagnostics.getColumn()) };
            return e;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.NotAnObject;

        var self: @This() = .{
            .name = try allocator.dupe(u8, namespace_name),
            .file_path = try allocator.dupe(u8, file_path),
            .modes = .{},
        };
        errdefer allocator.free(self.name);
        var config = parsed.value.object.iterator();
        while (config.next()) |mode_entry| {
            if (!std.mem.eql(u8, mode_entry.key_ptr.*, "settings")) continue;
            try self.load_settings(allocator, mode_entry.value_ptr.*);
        }

        if (!self.no_defaults and !std.mem.eql(u8, self.name, default_namespace) and self.fallback == null)
            self.fallback = if (is_builtin)
                try get_or_load_builtin_namespace(default_namespace)
            else
                try get_or_load_namespace(default_namespace);

        var lines_arena: std.heap.ArenaAllocator = .init(allocator);
        defer lines_arena.deinit();
        const lines = binding_lines(lines_arena.allocator(), json_string) catch std.StringHashMapUnmanaged(ModeLines).empty;

        var modes = parsed.value.object.iterator();
        while (modes.next()) |mode_entry| {
            if (std.mem.eql(u8, mode_entry.key_ptr.*, "settings")) continue;
            try self.load_mode(allocator, mode_entry.key_ptr.*, mode_entry.value_ptr.*, lines.get(mode_entry.key_ptr.*) orelse .{});
        }

        if (self.fallback) |fallback| {
            var iter = fallback.modes.iterator();
            while (iter.next()) |entry|
                if (self.get_mode(entry.key_ptr.*) == null)
                    try self.copy_mode(allocator, entry.key_ptr.*, entry.value_ptr);
        }
        return self;
    }

    fn load_settings(self: *@This(), allocator: std.mem.Allocator, settings_value: std.json.Value) LoadError!void {
        const JsonSettings = struct {
            init_command: ?[]const std.json.Value = null,
            deinit_command: ?[]const std.json.Value = null,
            inherit: ?[]const u8 = null,
            no_defaults: ?bool = null,
        };
        const parsed = try std.json.parseFromValue(JsonSettings, allocator, settings_value, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        self.fallback = if (parsed.value.inherit) |inherit|
            if (std.mem.eql(u8, inherit, builtin_inherit_marker))
                try get_or_load_builtin_namespace(self.name)
            else
                try get_or_load_namespace(inherit)
        else
            null;
        self.no_defaults = parsed.value.no_defaults orelse false;
        self.inherit_settings = parsed.value.inherit != null;
        if (parsed.value.init_command) |cmd|
            self.init_command = try Command.load(allocator, cmd)
        else if (self.inherit_settings) if (self.fallback) |fb| {
            self.init_command = fb.init_command;
        };
        if (parsed.value.deinit_command) |cmd|
            self.deinit_command = try Command.load(allocator, cmd)
        else if (self.inherit_settings) if (self.fallback) |fb| {
            self.deinit_command = fb.deinit_command;
        };
    }

    fn load_mode(self: *@This(), allocator: std.mem.Allocator, mode_name_: []const u8, mode_value: std.json.Value, lines: ModeLines) !void {
        const mode_name = try allocator.dupe(u8, mode_name_);
        const fallback_mode = if (self.fallback) |fallback| fallback.get_mode(mode_name) orelse fallback.get_mode(default_mode) else null;
        try self.modes.put(allocator, mode_name, try BindingSet.load(allocator, self.name, mode_name, mode_value, fallback_mode, self, lines));

        if (!std.mem.eql(u8, mode_name, default_mode)) return;
        const press = self.modes.get(default_mode).?.press.items;
        if (try hint_text(allocator, press, "toggle_keybind_hints")) |text| self.toggle_hints_text = text;
        if (try hint_text(allocator, press, "scroll_keybind_hints")) |text| self.scroll_hints_text = text;
        if (try hint_key(allocator, press, "toggle_keybind_hints")) |text| self.toggle_hints_key = text;
        if (try hint_key(allocator, press, "scroll_keybind_hints")) |text| self.scroll_hints_key = text;
        if (try hint_key(allocator, press, "toggle_keybind_hints_details")) |text| self.toggle_details_hints_key = text;
    }

    fn hint_text(allocator: std.mem.Allocator, bindings: []const Binding, command_name: []const u8) error{OutOfMemory}!?[]const u8 {
        const binding = find_hint_binding(bindings, command_name) orelse return null;
        return try std.fmt.allocPrint(allocator, "press {f}", .{key_event_sequence_fmt(binding.key_events)});
    }

    fn hint_key(allocator: std.mem.Allocator, bindings: []const Binding, command_name: []const u8) error{OutOfMemory}!?[]const u8 {
        const binding = find_hint_binding(bindings, command_name) orelse return null;
        return try std.fmt.allocPrint(allocator, "{f}", .{key_event_sequence_fmt(binding.key_events)});
    }

    fn find_hint_binding(bindings: []const Binding, command_name: []const u8) ?*const Binding {
        for (bindings) |*b|
            if (b.commands.len == 1 and std.mem.eql(u8, b.commands[0].command, command_name)) return b;
        return null;
    }

    fn copy_mode(self: *@This(), allocator: std.mem.Allocator, mode_name: []const u8, fallback_mode: *const BindingSet) !void {
        try self.modes.put(allocator, mode_name, try BindingSet.copy(allocator, mode_name, fallback_mode));
    }

    fn get_mode(self: *const @This(), mode_name: []const u8) ?*BindingSet {
        return self.modes.getPtr(mode_name);
    }
};

/// A stored command with arguments
const Command = struct {
    command: []const u8,
    args: []const u8,
    command_id: ?command.ID = null,

    fn execute(self: *@This()) !void {
        const id = self.command_id orelse
            command.get_id_cache(self.command, &self.command_id);
        var buf: [2048]u8 = undefined;
        @memcpy(buf[0..self.args.len], self.args);
        if (state().integer_argument) |int_arg| {
            if (cbor.match(self.args, .{}) catch false and has_integer_argument(id)) {
                state().integer_argument = null;
                try command.execute(id, self.command, command.fmt(.{int_arg}));
                return;
            }
        }
        try command.execute(id, self.command, .init(.{ .buf = buf[0..self.args.len] }));
    }

    fn execute_const(self: *const @This()) void {
        var buf: [2048]u8 = undefined;
        @memcpy(buf[0..self.args.len], self.args);
        command.executeName(self.command, .init(.{ .buf = buf[0..self.args.len] })) catch |e|
            log.err("ERROR: {s} {s}", .{ self.command, @errorName(e) });
    }

    fn has_integer_argument(id: command.ID) bool {
        const args = command.get_arguments(id) orelse return false;
        return args.len == 1 and args[0] == .integer;
    }

    fn load(allocator: std.mem.Allocator, tokens: []const std.json.Value) (error{WriteFailed} || parse_flow.ParseError || parse_vim.ParseError)!Command {
        if (tokens.len == 0) return error.InvalidFormat;
        var parse_state: enum { command, args } = .command;
        var args: std.ArrayList(std.json.Value) = .empty;
        defer args.deinit(allocator);
        var command_: []const u8 = &[_]u8{};

        for (tokens) |token| {
            switch (parse_state) {
                .command => {
                    if (token != .string) {
                        log.err("ERROR: invalid command token {any}", .{token});
                        return error.InvalidFormat;
                    }
                    command_ = try allocator.dupe(u8, token.string);
                    parse_state = .args;
                },
                .args => {
                    switch (token) {
                        .string, .integer, .float, .bool => {},
                        else => {
                            const json = try std.json.Stringify.valueAlloc(allocator, token, .{});
                            defer allocator.free(json);
                            log.err("ERROR: invalid command argument '{s}'", .{json});
                            return error.InvalidFormat;
                        },
                    }
                    try args.append(allocator, token);
                },
            }
        }

        var args_cbor: std.Io.Writer.Allocating = .init(allocator);
        defer args_cbor.deinit();
        const writer = &args_cbor.writer;
        try cbor.writeArrayHeader(writer, args.items.len);
        for (args.items) |arg| try cbor.writeJsonValue(writer, arg);
        return .{
            .command = command_,
            .args = try args_cbor.toOwnedSlice(),
        };
    }
};

const ModeLines = struct {
    press: []const usize = &.{},
    release: []const usize = &.{},
};

fn binding_lines(allocator: std.mem.Allocator, json_string: []const u8) !std.StringHashMapUnmanaged(ModeLines) {
    var scanner: std.json.Scanner = .initCompleteInput(allocator, json_string);
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);

    const Level = struct { is_object: bool, key: []const u8 = "", expect_key: bool = true };
    var stack: std.ArrayList(Level) = .empty;
    var press: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var release: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;

    while (true) {
        const token = try scanner.nextAlloc(allocator, .alloc_if_needed);
        const is_key = stack.items.len > 0 and stack.items[stack.items.len - 1].is_object and stack.items[stack.items.len - 1].expect_key;
        switch (token) {
            .end_of_document => break,
            .object_begin, .array_begin => {
                // a binding entry: top object -> mode object -> press/release array -> entry
                if (token == .array_begin and stack.items.len == 3 and !stack.items[2].is_object) {
                    const event = stack.items[1].key;
                    const lists = if (std.mem.eql(u8, event, "press")) &press else if (std.mem.eql(u8, event, "release")) &release else null;
                    if (lists) |l| {
                        const list = try l.getOrPut(allocator, stack.items[0].key);
                        if (!list.found_existing) list.value_ptr.* = .empty;
                        try list.value_ptr.append(allocator, @intCast(diagnostics.getLine()));
                    }
                }
                try stack.append(allocator, .{ .is_object = token == .object_begin });
                continue;
            },
            .object_end, .array_end => _ = stack.pop(),
            .string, .allocated_string => |key| if (is_key) {
                stack.items[stack.items.len - 1].key = key;
                stack.items[stack.items.len - 1].expect_key = false;
                continue;
            },
            else => {},
        }
        // a value is complete, the next string in an object is a key
        if (stack.items.len > 0 and stack.items[stack.items.len - 1].is_object)
            stack.items[stack.items.len - 1].expect_key = true;
    }

    var result: std.StringHashMapUnmanaged(ModeLines) = .empty;
    var press_it = press.iterator();
    while (press_it.next()) |e| (try result.getOrPutValue(allocator, e.key_ptr.*, .{})).value_ptr.press = e.value_ptr.items;
    var release_it = release.iterator();
    while (release_it.next()) |e| (try result.getOrPutValue(allocator, e.key_ptr.*, .{})).value_ptr.release = e.value_ptr.items;
    return result;
}

pub const SourceInfo = struct {
    mode: []const u8 = "",
    file: []const u8 = "",
    line: usize = 0,

    pub fn mode_name(self: SourceInfo) []const u8 {
        const sep = std.mem.indexOfScalar(u8, self.mode, '/') orelse return "";
        return self.mode[sep + 1 ..];
    }
};

//An association of an command with a triggering key chord
pub const Binding = struct {
    key_events: []KeyEvent,
    commands: []Command,
    description: []const u8 = "",
    source_info: SourceInfo = .{},

    fn len(self: Binding) usize {
        return self.key_events.items.len;
    }

    const MatchResult = enum { match_impossible, match_possible, matched };

    fn match(self: *const @This(), match_key_events: []const KeyEvent) MatchResult {
        if (self.key_events.len == 0) return .match_impossible;
        for (self.key_events, 0..) |key_event, i| {
            if (match_key_events.len <= i) return .match_possible;
            if (!keyevents_eql(key_event, match_key_events[i]))
                return .match_impossible;
        }
        return if (self.key_events.len == match_key_events.len) .matched else .match_possible;
    }

    fn keyevents_eql(lhs: KeyEvent, rhs: KeyEvent) bool {
        if (lhs.eql(rhs) or lhs.eql_unshifted(rhs)) return true;
        if (input.map_non_input_kp_key_to_regular_key(rhs.key)) |key| {
            var mapped = rhs;
            mapped.key = key;
            mapped.key_unshifted = key;
            if (lhs.eql(mapped) or lhs.eql_unshifted(mapped)) return true;
        }
        return false;
    }

    fn has_prefix(self: *const @This(), prefix: []const KeyEvent) bool {
        if (self.key_events.len <= prefix.len) return false; // must extend past the prefix
        for (prefix, 0..) |p, i|
            if (!keyevents_eql(p, self.key_events[i])) return false;
        return true;
    }

    fn with_prefix(self: *const @This(), allocator: std.mem.Allocator, prefix: []const KeyEvent) error{OutOfMemory}!@This() {
        const key_events = try allocator.alloc(KeyEvent, prefix.len + self.key_events.len);
        @memcpy(key_events[0..prefix.len], prefix);
        @memcpy(key_events[prefix.len..], self.key_events);
        return .{ .key_events = key_events, .commands = self.commands, .description = self.description, .source_info = self.source_info };
    }

    fn is_prefix_of(seq: []const KeyEvent, of: []const KeyEvent) bool {
        if (seq.len > of.len) return false;
        for (seq, 0..) |e, i|
            if (!keyevents_eql(e, of[i])) return false;
        return true;
    }
};

pub const KeybindHints = std.StringHashMapUnmanaged([]u8);

const max_listed_hint_keys = 7;
const sided_modifiers = [_][]const u8{ "shft", "ctrl", "alt", "super", "hyper", "meta" };

pub fn format_hint_keys(allocator: std.mem.Allocator, keys: *std.ArrayList([]const u8)) error{OutOfMemory}![]u8 {
    merge_sided_modifiers(keys);
    if (keys.items.len > max_listed_hint_keys)
        return std.fmt.allocPrint(allocator, "{s}, .. {s}", .{ keys.items[0], keys.items[keys.items.len - 1] });
    return std.mem.join(allocator, ", ", keys.items);
}

fn merge_sided_modifiers(keys: *std.ArrayList([]const u8)) void {
    for (sided_modifiers) |modifier| {
        var left_buf: [8]u8 = undefined;
        var right_buf: [8]u8 = undefined;
        const left = std.fmt.bufPrint(&left_buf, "l{s}", .{modifier}) catch unreachable;
        const right = std.fmt.bufPrint(&right_buf, "r{s}", .{modifier}) catch unreachable;
        const left_idx = index_of_string(keys.items, left) orelse continue;
        const right_idx = index_of_string(keys.items, right) orelse continue;
        keys.items[@min(left_idx, right_idx)] = modifier;
        _ = keys.orderedRemove(@max(left_idx, right_idx));
    }
}

pub fn index_of_string(keys: []const []const u8, key: []const u8) ?usize {
    for (keys, 0..) |k, i| if (std.mem.eql(u8, k, key)) return i;
    return null;
}

const max_key_sequence_time_interval = 1500;
const max_input_buffer_size = 4096;

const State = struct {
    namespace_arena: ?std.heap.ArenaAllocator = null,
    namespaces: NamespaceMap = .{},
    builtin_namespaces: NamespaceMap = .{},
    current_namespace: ?*const Namespace = null,
    load_failures: std.ArrayList(LoadFailure) = .empty,
    missing_modes: std.StringHashMapUnmanaged(void) = .empty,
    input_buffer: std.ArrayList(u8) = .empty,
    insert_command: []const u8 = "",
    insert_command_id: ?command.ID = null,
    last_key_event_timestamp_ms: i64 = 0,
    current_sequence: std.ArrayList(KeyEvent) = .empty,
    current_sequence_egc: std.ArrayList(u8) = .empty,
    global_bindings: std.ArrayList(*GlobalBinding) = .empty,
    next_global_id: GlobalId = 1,
    enable_match_events: bool = false,
    enable_insert_events: bool = false,
    integer_argument: ?usize = null,
    mode_flag: KeybindMode = .normal,
    filter_options: FilterOptions = .{},
    commands: Commands = undefined,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.load_failures.items) |failure| allocator.free(failure.file_path);
        self.load_failures.deinit(allocator);
        self.missing_modes.deinit(allocator);
        self.input_buffer.deinit(allocator);
        self.current_sequence.deinit(allocator);
        self.current_sequence_egc.deinit(allocator);
        for (self.global_bindings.items) |global| global.destroy(allocator);
        self.global_bindings.deinit(allocator);
        if (self.namespace_arena) |*arena| arena.deinit();
    }
};

fn state() *State {
    return SessionContext.current().state(State);
}

fn state_allocator() std.mem.Allocator {
    return SessionContext.current().allocator;
}

fn namespace_allocator() std.mem.Allocator {
    const s = state();
    if (s.namespace_arena == null) s.namespace_arena = .init(state_allocator());
    return s.namespace_arena.?.allocator();
}

pub const GlobalId = u32;
pub const GlobalBindError = error{ InvalidKeybind, ShadowsInsertMode, OutOfMemory };

const GlobalBinding = struct {
    id: GlobalId,
    binding: Binding,

    fn destroy(self: *GlobalBinding, allocator: std.mem.Allocator) void {
        allocator.free(self.binding.key_events);
        for (self.binding.commands) |cmd| {
            allocator.free(cmd.command);
            allocator.free(cmd.args);
        }
        allocator.free(self.binding.commands);
        allocator.free(self.binding.description);
        allocator.free(self.binding.source_info.mode);
        allocator.destroy(self);
    }
};

pub fn add_global_binding(keys: []const u8, command_name: []const u8, args: []const u8, description: []const u8, source: []const u8) GlobalBindError!GlobalId {
    const allocator = state_allocator();
    const key_events = parse_flow.parse_key_events(allocator, keys) catch |e| {
        if (!builtin.is_test)
            log.warn("invalid global keybind '{s}': {s} {s}", .{ keys, @errorName(e), parse_flow.parse_error_message });
        return error.InvalidKeybind;
    };
    errdefer allocator.free(key_events);
    if (key_events.len == 0) return error.InvalidKeybind;
    if (produces_text(key_events[0])) return error.ShadowsInsertMode;

    const binding_commands = try allocator.alloc(Command, 1);
    errdefer allocator.free(binding_commands);
    const command_ = try allocator.dupe(u8, command_name);
    errdefer allocator.free(command_);
    binding_commands[0] = .{ .command = command_, .args = try allocator.dupe(u8, args) };
    const description_ = try allocator.dupe(u8, description);
    errdefer allocator.free(description_);
    const source_ = try allocator.dupe(u8, source);
    errdefer allocator.free(source_);

    const id = state().next_global_id;
    const global = try allocator.create(GlobalBinding);
    errdefer allocator.destroy(global);
    global.* = .{
        .id = id,
        .binding = .{
            .key_events = key_events,
            .commands = binding_commands,
            .description = description_,
            .source_info = .{ .mode = source_ },
        },
    };
    try state().global_bindings.append(allocator, global);
    state().next_global_id += 1;
    return id;
}

pub fn remove_global_binding(id: GlobalId) void {
    for (state().global_bindings.items, 0..) |global, i| if (global.id == id) {
        _ = state().global_bindings.orderedRemove(i);
        global.destroy(state_allocator());
        return;
    };
}

fn with_global_bindings(
    allocator: std.mem.Allocator,
    bindings: []const Binding,
    sequence: ?[]const KeyEvent,
    select_mode: SelectMode,
) error{OutOfMemory}![]const Binding {
    var extra: std.ArrayList(Binding) = .empty;
    defer extra.deinit(allocator);
    for (state().global_bindings.items) |global| {
        if (!select(select_mode, &global.binding)) continue;
        if (sequence) |seq| switch (global.binding.match(seq)) {
            .matched, .match_possible => {},
            .match_impossible => continue,
        };
        try extra.append(allocator, global.binding);
    }
    if (extra.items.len == 0) return bindings;

    const combined = try allocator.alloc(Binding, bindings.len + extra.items.len);
    @memcpy(combined[0..bindings.len], bindings);
    @memcpy(combined[bindings.len..], extra.items);
    allocator.free(bindings);
    return combined;
}

pub fn current_global_bindings(allocator: std.mem.Allocator, select_mode: SelectMode) error{OutOfMemory}![]const Binding {
    return with_global_bindings(allocator, &.{}, null, select_mode);
}

fn produces_text(key_event: KeyEvent) bool {
    return key_event.modifiers & ~(input.mod.shift | input.mod.caps_lock) == 0 and
        !input.is_non_input_key(key_event.key);
}

//A Collection of keybindings
const BindingSet = struct {
    press: std.ArrayList(Binding) = .empty,
    release: std.ArrayList(Binding) = .empty,
    syntax: KeySyntax = .flow,
    on_match_failure: OnMatchFailure = .ignore,
    global_bindings: bool = true,
    name: []const u8,
    config_section: []const u8,
    line_numbers: LineNumbers = .inherit,
    cursor_shape: ?CursorShape = null,
    min_selection_chars: ?usize = null,
    mouse: MouseCommands = .{},
    focus_selection: ?[]const u8 = null,
    mode_insert_command: ?[]const u8 = null,
    insert_command: []const u8 = "",
    hints_cache: *HintsCache,
    init_command: ?Command = null,
    deinit_command: ?Command = null,
    own_and_intra_press: []const Binding = &.{},
    own_and_intra_release: []const Binding = &.{},

    const KeySyntax = enum { flow, vim };
    const OnMatchFailure = enum { insert, ignore, nothing };

    const HintsCache = struct {
        allocator: std.mem.Allocator,
        map: ?KeybindHints = null,
    };

    fn create_hints_cache(allocator: std.mem.Allocator) error{OutOfMemory}!*HintsCache {
        const cache = try allocator.create(HintsCache);
        cache.* = .{ .allocator = allocator };
        return cache;
    }

    fn load(allocator: std.mem.Allocator, namespace_name: []const u8, config_section: []const u8, mode_bindings: std.json.Value, fallback: ?*const BindingSet, namespace: *Namespace, lines: ModeLines) (error{ OutOfMemory, WriteFailed } || parse_flow.ParseError || parse_vim.ParseError || std.json.ParseFromValueError)!@This() {
        var self: @This() = .{ .name = undefined, .config_section = config_section, .hints_cache = try create_hints_cache(allocator) };

        const JsonConfig = struct {
            press: []const []const std.json.Value = &[_][]std.json.Value{},
            release: []const []const std.json.Value = &[_][]std.json.Value{},
            syntax: ?KeySyntax = null,
            on_match_failure: ?OnMatchFailure = null,
            global_bindings: ?bool = null,
            name: ?[]const u8 = null,
            line_numbers: ?LineNumbers = null,
            cursor: ?CursorShape = null,
            min_selection_chars: ?usize = null,
            inherit: ?[]const u8 = null,
            inherits: ?[][]const u8 = null,
            inherit_prefix: ?[]const []const []const u8 = null,
            inherit_breakout: ?[]const []const []const u8 = null,
            init_command: ?[]const std.json.Value = null,
            deinit_command: ?[]const std.json.Value = null,
            mouse_click: ?[]const u8 = null,
            mouse_double_click: ?[]const u8 = null,
            mouse_triple_click: ?[]const u8 = null,
            mouse_drag: ?[]const u8 = null,
            focus_selection: ?[]const u8 = null,
            insert_command: ?[]const u8 = null,
        };
        const parsed = try std.json.parseFromValue(JsonConfig, allocator, mode_bindings, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const inh: ?*const BindingSet = if (namespace.inherit_settings) fallback else null;
        self.syntax = parsed.value.syntax orelse if (inh) |f| f.syntax else .flow;
        self.on_match_failure = parsed.value.on_match_failure orelse if (inh) |f| f.on_match_failure else .insert;
        self.global_bindings = parsed.value.global_bindings orelse if (inh) |f| f.global_bindings else true;
        self.name = try allocator.dupe(u8, parsed.value.name orelse if (inh) |f| f.name else namespace_name);
        self.line_numbers = parsed.value.line_numbers orelse if (inh) |f| f.line_numbers else .inherit;
        self.cursor_shape = parsed.value.cursor orelse if (inh) |f| f.cursor_shape else null;
        self.min_selection_chars = parsed.value.min_selection_chars orelse if (inh) |f| f.min_selection_chars else null;
        inline for (.{ "click", "double_click", "triple_click", "drag" }) |field| {
            @field(self.mouse, field) = if (@field(parsed.value, "mouse_" ++ field)) |name|
                try allocator.dupe(u8, name)
            else if (inh) |f| @field(f.mouse, field) else null;
        }
        self.focus_selection = if (parsed.value.focus_selection) |name|
            try allocator.dupe(u8, name)
        else if (inh) |f| f.focus_selection else null;
        self.mode_insert_command = if (parsed.value.insert_command) |name|
            try allocator.dupe(u8, name)
        else if (inh) |f| f.mode_insert_command else null;
        if (parsed.value.init_command) |cmd|
            self.init_command = try Command.load(allocator, cmd)
        else if (inh) |f| {
            self.init_command = f.init_command;
        }
        if (parsed.value.deinit_command) |cmd|
            self.deinit_command = try Command.load(allocator, cmd)
        else if (inh) |f| {
            self.deinit_command = f.deinit_command;
        }
        const source_info: SourceInfo = .{
            .mode = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ namespace_name, config_section }),
            .file = namespace.file_path,
        };
        try self.load_event(allocator, &self.press, input.event.press, parsed.value.press, source_info, lines.press);
        try self.load_event(allocator, &self.release, input.event.release, parsed.value.release, source_info, lines.release);
        var index_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer index_arena.deinit();
        const temp = index_arena.allocator();
        var press: MergeList = try .init(temp, &self.press);
        var release: MergeList = try .init(temp, &self.release);
        if (namespace.inherit_settings) {
            const intra: []const []const u8 = if (parsed.value.inherits) |s| s else if (parsed.value.inherit) |s| &.{s} else &.{};
            for (intra) |parent_name| if (namespace.get_mode(parent_name)) |sib| {
                for (sib.own_and_intra_press) |binding| try press.append_if_not_match(allocator, temp, binding);
                for (sib.own_and_intra_release) |binding| try release.append_if_not_match(allocator, temp, binding);
            };
            self.own_and_intra_press = try allocator.dupe(Binding, self.press.items);
            self.own_and_intra_release = try allocator.dupe(Binding, self.release.items);
            if (fallback) |fallback_| {
                for (fallback_.press.items) |binding| try press.append_if_not_match(allocator, temp, binding);
                for (fallback_.release.items) |binding| try release.append_if_not_match(allocator, temp, binding);
            }
        } else if (parsed.value.inherits) |sibling_fallbacks| {
            for (sibling_fallbacks) |sibling_fallback| if (namespace.get_mode(sibling_fallback)) |sib| {
                for (sib.press.items) |binding| try press.append_if_not_match(allocator, temp, binding);
                for (sib.release.items) |binding| try release.append_if_not_match(allocator, temp, binding);
            };
        } else if (parsed.value.inherit) |sibling_fallback| {
            if (namespace.get_mode(sibling_fallback)) |sib| {
                for (sib.press.items) |binding| try press.append_if_not_match(allocator, temp, binding);
                for (sib.release.items) |binding| try release.append_if_not_match(allocator, temp, binding);
            }
        } else if (fallback) |fallback_| {
            for (fallback_.press.items) |binding| try press.append_if_not_match(allocator, temp, binding);
            for (fallback_.release.items) |binding| try release.append_if_not_match(allocator, temp, binding);
        }
        if (parsed.value.inherit_prefix) |prefix_inherits| {
            for (prefix_inherits) |entry| {
                if (entry.len < 2) {
                    log.err("ERROR: invalid inherit_prefix entry {any}", .{entry});
                    continue;
                }
                const prefix = switch (self.syntax) {
                    .flow => parse_flow.parse_key_events(allocator, entry[0]),
                    .vim => parse_vim.parse_key_events(allocator, entry[0]),
                } catch |e| {
                    log.err("ERROR: invalid inherit_prefix key '{s}': {s}", .{ entry[0], @errorName(e) });
                    continue;
                };
                defer allocator.free(prefix);
                if (prefix.len == 0) continue;
                for (entry[1..]) |parent_name| {
                    const parent = namespace.get_mode(parent_name) orelse {
                        log.err("ERROR: inherit_prefix unknown mode '{s}'", .{parent_name});
                        continue;
                    };
                    for (parent.press.items) |b|
                        if (b.has_prefix(prefix)) try press.append_if_not_match(allocator, temp, b);
                    for (parent.release.items) |b|
                        if (b.has_prefix(prefix)) try release.append_if_not_match(allocator, temp, b);
                }
            }
        }
        if (parsed.value.inherit_breakout) |breakouts| {
            for (breakouts) |entry| {
                if (entry.len < 2) {
                    log.err("ERROR: invalid inherit_breakout entry {any}", .{entry});
                    continue;
                }
                const prefix = switch (self.syntax) {
                    .flow => parse_flow.parse_key_events(allocator, entry[0]),
                    .vim => parse_vim.parse_key_events(allocator, entry[0]),
                } catch |e| {
                    log.err("ERROR: invalid inherit_breakout key '{s}': {s}", .{ entry[0], @errorName(e) });
                    continue;
                };
                defer allocator.free(prefix);
                if (prefix.len == 0) continue;
                // claim breakout key
                remove_prefixes_of(&self.press, prefix);
                remove_prefixes_of(&self.release, prefix);
                try press.reindex(temp);
                try release.reindex(temp);
                for (entry[1..]) |parent_name| {
                    const parent = namespace.get_mode(parent_name) orelse {
                        log.err("ERROR: inherit_breakout unknown mode '{s}'", .{parent_name});
                        continue;
                    };
                    for (parent.press.items) |b|
                        try press.append_if_not_match(allocator, temp, try b.with_prefix(allocator, prefix));
                    for (parent.release.items) |b|
                        try release.append_if_not_match(allocator, temp, try b.with_prefix(allocator, prefix));
                }
            }
        }
        drop_unbound(&self.press);
        drop_unbound(&self.release);
        return self;
    }

    fn load_event(self: *BindingSet, allocator: std.mem.Allocator, dest: *std.ArrayList(Binding), event: input.Event, bindings: []const []const std.json.Value, source_info: SourceInfo, lines: []const usize) (error{WriteFailed} || parse_flow.ParseError || parse_vim.ParseError)!void {
        _ = event;
        bindings: for (bindings, 0..) |binding_entry, idx| {
            const entry = if (binding_entry.len > 0 and binding_entry[0] == .object) blk: {
                if (!match_filter(binding_entry[0].object, source_info.mode)) continue :bindings;
                break :blk binding_entry[1..];
            } else binding_entry;
            if (entry.len < 2) {
                log.err("ERROR: invalid binding definition {any}", .{entry});
                continue :bindings;
            }
            // the key field is either "keys" or ["keys", "description"]
            var keys: []const u8 = undefined;
            var description: []const u8 = "";
            switch (entry[0]) {
                .string => |str| keys = str,
                .array => |fields| {
                    if (fields.items.len == 0 or fields.items.len > 2 or fields.items[0] != .string) {
                        log.err("ERROR: invalid binding key definition {any}", .{entry[0]});
                        continue :bindings;
                    }
                    keys = fields.items[0].string;
                    if (fields.items.len > 1) {
                        if (fields.items[1] != .string) {
                            log.err("ERROR: invalid binding description {any}", .{fields.items[1]});
                            continue :bindings;
                        }
                        description = fields.items[1].string;
                    }
                },
                else => {
                    log.err("ERROR: invalid binding key definition {any}", .{entry[0]});
                    continue :bindings;
                },
            }

            const key_events = switch (self.syntax) {
                .flow => parse_flow.parse_key_events(allocator, keys) catch |e| {
                    log.err("ERROR: {s} {s}", .{ @errorName(e), parse_flow.parse_error_message });
                    break;
                },
                .vim => parse_vim.parse_key_events(allocator, keys) catch |e| {
                    log.err("ERROR: {s} {s}", .{ @errorName(e), parse_vim.parse_error_message });
                    break;
                },
            };
            errdefer allocator.free(key_events);

            const cmd = entry[1];
            var cmds: std.ArrayList(Command) = .empty;
            defer cmds.deinit(allocator);
            if (cmd == .string) {
                try cmds.append(allocator, try Command.load(allocator, entry[1..]));
            } else {
                for (entry[1..]) |cmd_entry| {
                    if (cmd_entry != .array) {
                        const json = try std.json.Stringify.valueAlloc(allocator, cmd_entry, .{});
                        defer allocator.free(json);
                        log.err("ERROR: invalid command definition {s}", .{json});
                        continue :bindings;
                    }
                    try cmds.append(allocator, try Command.load(allocator, cmd_entry.array.items));
                }
            }
            try dest.append(allocator, .{
                .key_events = key_events,
                .commands = try cmds.toOwnedSlice(allocator),
                .description = try allocator.dupe(u8, description),
                .source_info = .{
                    .mode = source_info.mode,
                    .file = source_info.file,
                    .line = if (idx < lines.len) lines[idx] else 0,
                },
            });
        }
    }

    /// keys are ANDed and values are ORed
    fn match_filter(filter: std.json.ObjectMap, mode_name: []const u8) bool {
        var matched = true;
        var iter = filter.iterator();
        while (iter.next()) |field| {
            const key = field.key_ptr.*;
            const value = field.value_ptr.*;
            const field_matched = if (std.mem.eql(u8, key, "os"))
                match_filter_values(std.Target.Os.Tag, mode_name, key, value, state().filter_options.os) orelse return false
            else if (std.mem.eql(u8, key, "ui"))
                match_filter_values(KeybindUi, mode_name, key, value, state().filter_options.ui) orelse return false
            else {
                log.info("{s}: unknown keybind filter '{s}', binding skipped", .{ mode_name, key });
                return false;
            };
            matched = matched and field_matched;
        }
        return matched;
    }

    fn match_filter_values(T: type, mode_name: []const u8, key: []const u8, value: std.json.Value, current: T) ?bool {
        switch (value) {
            .string => |str| return (filter_value(T, mode_name, key, str) orelse return null) == current,
            .array => |values| {
                var matched = false;
                for (values.items) |item| {
                    if (item != .string) {
                        log.info("{s}: keybind filter '{s}' values must be strings, binding skipped", .{ mode_name, key });
                        return null;
                    }
                    if ((filter_value(T, mode_name, key, item.string) orelse return null) == current) matched = true;
                }
                return matched;
            },
            else => {
                log.info("{s}: keybind filter '{s}' must be a string or an array of strings, binding skipped", .{ mode_name, key });
                return null;
            },
        }
    }

    fn filter_value(T: type, mode_name: []const u8, key: []const u8, str: []const u8) ?T {
        return std.meta.stringToEnum(T, str) orelse {
            log.info("{s}: unknown value '{s}' for keybind filter '{s}', binding skipped", .{ mode_name, str, key });
            return null;
        };
    }

    fn copy(allocator: std.mem.Allocator, config_section: []const u8, fallback: *const BindingSet) error{OutOfMemory}!@This() {
        var self: @This() = .{ .name = fallback.name, .config_section = config_section, .hints_cache = try create_hints_cache(allocator) };
        self.on_match_failure = fallback.on_match_failure;
        self.global_bindings = fallback.global_bindings;
        self.line_numbers = fallback.line_numbers;
        self.cursor_shape = fallback.cursor_shape;
        self.min_selection_chars = fallback.min_selection_chars;
        self.mouse = fallback.mouse;
        self.focus_selection = fallback.focus_selection;
        self.mode_insert_command = fallback.mode_insert_command;
        self.init_command = fallback.init_command;
        self.deinit_command = fallback.deinit_command;
        for (fallback.press.items) |binding| try self.press.append(allocator, binding);
        for (fallback.release.items) |binding| try self.release.append(allocator, binding);
        return self;
    }

    /// Bind a key to "unbind" instead of a command to remove it. The sequence is
    /// claimed (and then dropped), so an inherited mode cannot supply it.
    pub const unbind = "unbind";

    fn is_unbind(binding: *const Binding) bool {
        return binding.commands.len == 1 and std.mem.eql(u8, binding.commands[0].command, unbind);
    }

    fn drop_unbound(dest: *std.ArrayList(Binding)) void {
        var i = dest.items.len;
        while (i > 0) {
            i -= 1;
            if (is_unbind(&dest.items[i])) _ = dest.orderedRemove(i);
        }
    }

    const MergeList = struct {
        list: *std.ArrayList(Binding),
        by_key: KeyIndex = .empty,
        by_key_unshifted: KeyIndex = .empty,
        not_empty: usize = 0,

        const KeyIndex = std.AutoHashMapUnmanaged(input.Key, std.ArrayList(usize));

        fn init(temp: std.mem.Allocator, list: *std.ArrayList(Binding)) error{OutOfMemory}!MergeList {
            var self: MergeList = .{ .list = list };
            try self.reindex(temp);
            return self;
        }

        fn reindex(self: *MergeList, temp: std.mem.Allocator) error{OutOfMemory}!void {
            self.by_key = .empty;
            self.by_key_unshifted = .empty;
            self.not_empty = 0;
            for (self.list.items, 0..) |*binding, i| try self.add(temp, binding, i);
        }

        fn add(self: *MergeList, temp: std.mem.Allocator, binding: *const Binding, i: usize) error{OutOfMemory}!void {
            if (binding.key_events.len == 0) return;
            self.not_empty += 1;
            const first = binding.key_events[0];
            try add_to(temp, &self.by_key, first.key, i);
            try add_to(temp, &self.by_key_unshifted, first.key_unshifted, i);
        }

        fn add_to(temp: std.mem.Allocator, index: *KeyIndex, key: input.Key, i: usize) error{OutOfMemory}!void {
            const entry = try index.getOrPut(temp, key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(temp, i);
        }

        fn append_if_not_match(self: *MergeList, allocator: std.mem.Allocator, temp: std.mem.Allocator, new_binding: Binding) error{OutOfMemory}!void {
            if (self.can_match(new_binding.key_events)) return;
            try self.add(temp, &new_binding, self.list.items.len);
            try self.list.append(allocator, new_binding);
        }

        fn can_match(self: *const MergeList, key_events: []const KeyEvent) bool {
            if (key_events.len == 0) return self.not_empty > 0;
            const first = key_events[0];
            const keypad = input.map_non_input_kp_key_to_regular_key(first.key);
            const lookups = [_]struct { *const KeyIndex, ?input.Key }{
                .{ &self.by_key, first.key },
                .{ &self.by_key, keypad },
                .{ &self.by_key_unshifted, first.key_unshifted },
                .{ &self.by_key_unshifted, keypad },
            };
            for (lookups) |lookup| {
                const index, const key = lookup;
                const candidates = index.get(key orelse continue) orelse continue;
                for (candidates.items) |i| if (self.list.items[i].match(key_events) != .match_impossible) return true;
            }
            return false;
        }
    };

    fn remove_prefixes_of(dest: *std.ArrayList(Binding), prefix: []const KeyEvent) void {
        var i: usize = 0;
        while (i < dest.items.len) {
            const key_events = dest.items[i].key_events;
            if (Binding.is_prefix_of(key_events, prefix))
                _ = dest.orderedRemove(i)
            else
                i += 1;
        }
    }

    fn hints(self: *const @This()) *const KeybindHints {
        const cache = self.hints_cache;
        if (cache.map == null) {
            cache.map = .{};
            self.build_hints(cache.allocator, &cache.map.?) catch {};
        }
        return &cache.map.?;
    }

    fn build_hints(self: *const @This(), allocator: std.mem.Allocator, hints_map: *KeybindHints) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const temp = arena.allocator();
        var keys_map: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;

        for (self.press.items) |binding| {
            var key_text: std.Io.Writer.Allocating = .init(temp);
            const writer = &key_text.writer;
            const count = binding.key_events.len;
            for (binding.key_events, 0..) |key_, n| {
                var key = key_;
                key.event = 0;
                switch (self.syntax) {
                    // .flow => {
                    else => {
                        try writer.print("{f}", .{key});
                        if (n < count - 1)
                            try writer.writeAll(" ");
                    },
                }
            }
            const entry = try keys_map.getOrPut(temp, binding.commands[0].command);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(temp, key_text.written());
        }

        var it = keys_map.iterator();
        while (it.next()) |entry| {
            const hint = try format_hint_keys(allocator, entry.value_ptr);
            if (try hints_map.fetchPut(allocator, entry.key_ptr.*, hint)) |previous| allocator.free(previous.value);
        }
    }

    fn set_insert_command(self: *@This(), insert_command: []const u8) void {
        self.insert_command = insert_command;
    }

    fn insert_bytes(self: *const @This(), bytes: []const u8) !void {
        if (state().input_buffer.items.len + 4 > max_input_buffer_size)
            try self.flush();
        try state().input_buffer.appendSlice(state_allocator(), bytes);
    }

    fn flush(self: *const @This()) !void {
        if (state().input_buffer.items.len > 0) {
            defer state().input_buffer.clearRetainingCapacity();
            const insert_command = self.mode_insert_command orelse self.insert_command;
            if (!std.mem.eql(u8, insert_command, state().insert_command)) {
                state().insert_command = insert_command;
                state().insert_command_id = null;
            }
            if (state().enable_insert_events)
                self.send_insert_event(state().insert_command, state().input_buffer.items);
            const id = state().insert_command_id orelse
                command.get_id_cache(state().insert_command, &state().insert_command_id);
            if (!builtin.is_test) {
                if (self.mode_insert_command) |_|
                    try command.execute(id, state().insert_command, command.fmt(.{ state().input_buffer.items, self.insert_command }))
                else
                    try command.execute(id, state().insert_command, command.fmt(.{state().input_buffer.items}));
            }
        }
    }

    pub fn receive(self: *const @This(), _: tp.pid_ref, m: tp.message) error{Exit}!bool {
        var event: input.Event = 0;
        var keypress: input.Key = 0;
        var keypress_shifted: input.Key = 0;
        var text: []const u8 = "";
        var modifiers: input.Mods = 0;

        if (try m.match(.{
            "I",
            tp.extract(&event),
            tp.extract(&keypress),
            tp.extract(&keypress_shifted),
            tp.extract(&text),
            tp.extract(&modifiers),
            tp.more,
        })) {
            const key_event = input.KeyEvent.from_message(event, keypress, keypress_shifted, text, modifiers);
            if (self.process_key_event(key_event) catch |e| return tp.exit_error(e, @errorReturnTrace())) |binding| {
                if (state().enable_match_events)
                    self.send_match_event(if (key_event.event != input.event.release)
                        state().current_sequence.items
                    else
                        &[_]KeyEvent{key_event}, binding);

                if (key_event.event != input.event.release) {
                    state().current_sequence.clearRetainingCapacity();
                    state().current_sequence_egc.clearRetainingCapacity();
                }

                for (binding.commands) |*cmd| try cmd.execute();
                return true;
            }
        } else if (try m.match(.{"F"})) {
            self.flush() catch |e| return tp.exit_error(e, @errorReturnTrace());
        }
        return false;
    }

    fn single_codepoint(text: []const u8) ?input.Key {
        const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
        if (len != text.len) return null;
        return std.unicode.utf8Decode(text) catch null;
    }

    fn is_unmodified_text(key_event: KeyEvent, text: []const u8) bool {
        const cp = single_codepoint(text) orelse return false;
        const base = key_event.key_unshifted;
        if (base < 128 and cp < 128 and std.ascii.isAlphabetic(@intCast(base)))
            return std.ascii.toLower(@intCast(cp)) == base;
        return cp == base;
    }

    //register a key press and try to match it with a binding
    fn process_key_event(self: *const @This(), key_event_: KeyEvent) !?*Binding {
        var key_event = key_event_;
        const event = key_event.event;
        const text = key_event.text;
        var codepoint_buf: [6]u8 = undefined;
        const codepoint = codepoint: {
            const bytes = input.ucs32_to_utf8(&[_]u32{key_event.key}, &codepoint_buf) catch break :codepoint &.{};
            break :codepoint codepoint_buf[0..bytes];
        };

        //ignore modifiers for modifier key events
        key_event.modifiers = switch (key_event.key) {
            input.key.left_control, input.key.right_control => 0,
            input.key.left_alt, input.key.right_alt => 0,
            input.key.left_shift, input.key.right_shift => 0,
            input.key.left_super, input.key.right_super => 0,
            input.key.iso_level_3_shift, input.key.iso_level_5_shift => 0,
            else => switch (state().mode_flag) {
                .ignore_alt_text_modifiers, .ignore_alt_text_modifiers_ghostty => |m| if (text.len == 0 or switch (m) {
                    .ignore_alt_text_modifiers => std.mem.eql(u8, text, codepoint),
                    .ignore_alt_text_modifiers_ghostty => is_unmodified_text(key_event, text),
                    else => unreachable,
                })
                    key_event.modifiers
                else blk: {
                    if (single_codepoint(text)) |cp| key_event.key = cp;
                    break :blk key_event.modifiers & ~input.mod.alt;
                },
                .normal => key_event.modifiers,
            },
        };

        if (event == input.event.release)
            return self.process_key_release_event(key_event);

        //clear key history if enough time has passed since last key press
        const timestamp = root.get_now().toMilliseconds();
        if (state().last_key_event_timestamp_ms - timestamp > max_key_sequence_time_interval) {
            try self.terminate_sequence(.timeout);
        }
        state().last_key_event_timestamp_ms = timestamp;

        if (state().current_sequence.items.len > 0 and input.is_modifier(key_event.key))
            return null;

        try state().current_sequence.append(state_allocator(), key_event);
        if ((key_event.modifiers & ~(input.mod.shift | input.mod.caps_lock) == 0) and !input.is_non_input_key(key_event.key)) {
            const bytes = if (text.len > 0) text else codepoint;
            try state().current_sequence_egc.appendSlice(state_allocator(), bytes);
        }

        var all_matches_impossible = true;

        for (self.press.items) |*binding| {
            switch (binding.match(state().current_sequence.items)) {
                .matched => return binding,
                .match_possible => {
                    all_matches_impossible = false;
                },
                .match_impossible => {},
            }
        }
        if (!all_matches_impossible) return null;

        var global_impossible = true;
        if (self.global_bindings) for (state().global_bindings.items) |global| {
            switch (global.binding.match(state().current_sequence.items)) {
                .matched => return &global.binding,
                .match_possible => {
                    global_impossible = false;
                },
                .match_impossible => {},
            }
        };
        if (global_impossible) {
            try self.terminate_sequence(.match_impossible);
        }
        return null;
    }

    fn process_key_release_event(self: *const @This(), event: KeyEvent) !?*Binding {
        for (self.release.items) |*binding| {
            switch (binding.match(&[_]KeyEvent{event})) {
                .matched => return binding,
                .match_possible => {},
                .match_impossible => {},
            }
        }
        return null;
    }

    const AbortType = enum { timeout, match_impossible };
    fn terminate_sequence(self: *const @This(), abort_type: AbortType) anyerror!void {
        if (abort_type == .match_impossible) {
            switch (self.on_match_failure) {
                .insert => if (state().current_sequence_egc.items.len > 0)
                    try self.insert_bytes(state().current_sequence_egc.items)
                else
                    log_keyhints_message(),
                .ignore => log_keyhints_message(),
                .nothing => {},
            }
            state().current_sequence.clearRetainingCapacity();
            state().current_sequence_egc.clearRetainingCapacity();
        } else if (abort_type == .timeout) {
            try self.insert_bytes(state().current_sequence_egc.items);
            state().current_sequence_egc.clearRetainingCapacity();
            state().current_sequence.clearRetainingCapacity();
        }
    }

    fn send_match_event(self: *const @This(), key_events: []const KeyEvent, binding: *const Binding) void {
        var buf: [tp.max_message_size]u8 = undefined;
        var stream: std.Io.Writer = .fixed(&buf);

        var key_event_buf: [256]u8 = undefined;
        var key_event_str: std.Io.Writer = .fixed(&key_event_buf);
        key_event_str.print("{f}", .{key_event_sequence_long_fmt(key_events)}) catch return;

        cbor.writeArrayHeader(&stream, 8) catch return;
        cbor.writeValue(&stream, "K") catch return;
        cbor.writeValue(&stream, get_namespace()) catch return;
        cbor.writeValue(&stream, self.config_section) catch return;
        cbor.writeValue(&stream, key_event_str.buffered()) catch return;
        cbor.writeArrayHeader(&stream, binding.commands.len) catch return;
        for (binding.commands) |cmd| {
            cbor.writeArrayHeader(&stream, 2) catch return;
            cbor.writeValue(&stream, cmd.command) catch return;
            stream.writeAll(cmd.args) catch return;
        }
        cbor.writeValue(&stream, binding.source_info.mode) catch return;
        cbor.writeValue(&stream, binding.source_info.file) catch return;
        cbor.writeValue(&stream, binding.source_info.line) catch return;
        _ = tp.self_pid().send_raw(.{ .buf = stream.buffered() }) catch {};
    }

    fn send_insert_event(self: *const @This(), insert_cmd: []const u8, bytes: []const u8) void {
        _ = tp.self_pid().send(.{ "N", get_namespace(), self.config_section, insert_cmd, bytes }) catch {};
    }

    fn log_keyhints_message() void {
        const namespace = state().current_namespace orelse return;
        for (state().current_sequence.items) |item| switch (item.key) {
            input.key.left_control, input.key.right_control => return,
            input.key.left_alt, input.key.right_alt => return,
            input.key.left_shift, input.key.right_shift => return,
            input.key.left_super, input.key.right_super => return,
            input.key.iso_level_3_shift, input.key.iso_level_5_shift => return,
            else => {},
        };
        log.info("{f} is unbound, {s} for key hints", .{
            current_key_event_sequence_fmt(),
            namespace.toggle_hints_text,
        });
    }

    /// Retrieve bindings that will match a key event sequence
    pub fn get_matches_for_key_event_sequence(
        self: *const @This(),
        allocator: std.mem.Allocator,
        sequence: []const KeyEvent,
        select_mode: SelectMode,
    ) error{OutOfMemory}![]const Binding {
        var matches: std.ArrayList(Binding) = .empty;
        for (self.press.items) |*binding| switch (binding.match(sequence)) {
            .matched, .match_possible => {
                if (select(select_mode, binding))
                    (try matches.addOne(allocator)).* = binding.*;
            },
            .match_impossible => {},
        };
        return matches.toOwnedSlice(allocator);
    }

    /// Retrieve possibly filtered bindings
    pub fn get_bindings(
        self: *const @This(),
        allocator: std.mem.Allocator,
        select_mode: SelectMode,
        source: BindingSource,
    ) error{OutOfMemory}![]const Binding {
        var matches: std.ArrayList(Binding) = .empty;
        for (self.press.items) |*binding| if (select(select_mode, binding) and self.is_from(binding, source)) {
            (try matches.addOne(allocator)).* = binding.*;
        };
        return matches.toOwnedSlice(allocator);
    }

    fn is_from(self: *const @This(), binding: *const Binding, source: BindingSource) bool {
        return switch (source) {
            .all => true,
            .mode => std.mem.eql(u8, binding.source_info.mode_name(), self.config_section),
        };
    }
};

pub const SelectMode = enum { all, no_keypad };

/// mode: only bindings defined in the mode itself or in a mode of the same name in a fallback namespace
pub const BindingSource = enum { all, mode };

fn select(select_mode: SelectMode, binding: *const Binding) bool {
    if (binding.commands.len == 1 and std.mem.eql(u8, binding.commands[0].command, "home_sheeran"))
        return false;
    return switch (select_mode) {
        .no_keypad => blk: {
            for (binding.key_events) |key_event| switch (key_event.key) {
                input.key.kp_0,
                input.key.kp_1,
                input.key.kp_2,
                input.key.kp_3,
                input.key.kp_4,
                input.key.kp_5,
                input.key.kp_6,
                input.key.kp_7,
                input.key.kp_8,
                input.key.kp_9,
                input.key.kp_decimal,
                input.key.kp_divide,
                input.key.kp_multiply,
                input.key.kp_subtract,
                input.key.kp_add,
                input.key.kp_enter,
                input.key.kp_equal,
                input.key.kp_separator,
                input.key.kp_left,
                input.key.kp_right,
                input.key.kp_up,
                input.key.kp_down,
                input.key.kp_page_up,
                input.key.kp_page_down,
                input.key.kp_home,
                input.key.kp_end,
                input.key.kp_insert,
                input.key.kp_delete,
                input.key.kp_begin,
                => break :blk false,

                else => {},
            };
            break :blk true;
        },
        .all => true,
    };
}

pub const LineNumbers = enum {
    inherit,
    absolute,
    relative,
};

pub fn get_builtin_namespace(namespace_name: []const u8) ?[]const u8 {
    return builtin_keybinds.get(namespace_name);
}

pub fn namespace_config_exists(allocator: std.mem.Allocator, namespace_name: []const u8) bool {
    if (root.read_keybind_namespace(allocator, namespace_name)) |content| {
        allocator.free(content);
        return true;
    }
    return false;
}

pub fn namespace_config_file_name(namespace_name: []const u8, buffer: []u8) ![]const u8 {
    return try root.get_keybind_namespace_file_name(namespace_name, buffer);
}

pub fn create_inherit_namespace(allocator: std.mem.Allocator, name: []const u8) !void {
    const builtin_json = builtin_keybinds.get(name) orelse return error.NotFound;
    const content = try build_inherit_namespace_content(allocator, builtin_json);
    defer allocator.free(content);
    try root.write_keybind_namespace(name, content);
}

fn build_inherit_namespace_content(allocator: std.mem.Allocator, builtin_json: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, builtin_json, .{});
    defer parsed.deinit();
    var content: std.Io.Writer.Allocating = .init(allocator);
    defer content.deinit();
    const writer = &content.writer;
    try writer.writeAll("{\n");
    try writer.print("    \"settings\": {{ \"inherit\": \"{s}\" }}", .{Namespace.builtin_inherit_marker});
    if (parsed.value == .object) {
        var it = parsed.value.object.iterator();
        while (it.next()) |entry| {
            const mode_name = entry.key_ptr.*;
            if (std.mem.eql(u8, mode_name, "settings")) continue;
            try writer.print(",\n    \"{s}\": {{", .{mode_name});
            var first = true;
            if (entry.value_ptr.* == .object) {
                var fields = entry.value_ptr.object.iterator();
                while (fields.next()) |f| {
                    const key = f.key_ptr.*;
                    if (std.mem.eql(u8, key, "press") or std.mem.eql(u8, key, "release")) continue;
                    const json = try std.json.Stringify.valueAlloc(allocator, f.value_ptr.*, .{});
                    defer allocator.free(json);
                    try writer.print("{s} \"{s}\": {s}", .{ if (first) "" else ",", key, json });
                    first = false;
                }
            }
            try writer.print("{s} \"press\": [] }}", .{if (first) "" else ","});
        }
    }
    try writer.writeAll("\n}\n");
    return content.toOwnedSlice();
}

const KeyEventSequenceFmt = struct {
    key_events: []const KeyEvent,

    pub fn format(self: @This(), writer: anytype) !void {
        var first = true;
        for (self.key_events) |key_event| {
            if (first) {
                first = false;
            } else {
                try writer.print(" ", .{});
            }
            try writer.print("{f}", .{input.key_event_short_fmt(key_event)});
        }
    }
};

const KeyEventSequenceLongFmt = struct {
    key_events: []const KeyEvent,

    pub fn format(self: @This(), writer: anytype) !void {
        var first = true;
        for (self.key_events) |key_event| {
            if (first) {
                first = false;
            } else {
                try writer.print(" ", .{});
            }
            if (key_event.event == input.event.press) {
                try writer.print("{f}", .{input.key_event_short_fmt(key_event)});
            } else {
                try writer.print("{f}:{f}", .{ input.event_fmt(key_event.event), input.key_event_short_fmt(key_event) });
            }
        }
    }
};

pub fn key_event_sequence_fmt(key_events: []const KeyEvent) KeyEventSequenceFmt {
    return .{ .key_events = key_events };
}

pub fn key_event_sequence_long_fmt(key_events: []const KeyEvent) KeyEventSequenceLongFmt {
    return .{ .key_events = key_events };
}

pub fn current_key_event_sequence_fmt() KeyEventSequenceFmt {
    return .{ .key_events = state().current_sequence.items };
}

pub fn current_key_event_sequence_long_fmt() KeyEventSequenceLongFmt {
    return .{ .key_events = state().current_sequence.items };
}

pub fn key_event_sequence_pending() bool {
    return state().current_sequence.items.len > 0;
}

pub fn current_integer_argument() ?usize {
    return state().integer_argument;
}

pub fn clear_integer_argument() void {
    state().integer_argument = null;
}

pub fn set_integer_argument(value: ?usize) void {
    state().integer_argument = value;
}

const expectEqual = std.testing.expectEqual;

const parse_test_cases = .{
    //input, expected
    .{ "j", &.{"j"} },
    .{ "J", &.{"J"} },
    .{ "jk", &.{ "j", "k" } },
    .{ "<Space>", &.{"space"} },
    .{ "<C-x><C-c>", &.{ "ctrl+x", "ctrl+c" } },
    .{ "<A-x><Tab>", &.{ "alt+x", "tab" } },
    .{ "<S-A-x><D-Del>", &.{ "alt+shift+x", "super+delete" } },
    .{ ".", &.{"."} },
    .{ ",", &.{","} },
    .{ "`", &.{"`"} },
    .{ "_<Home>", &.{ "_", "home" } },
    .{ "<S--><Home>", &.{ "shift+-", "home" } },
};

test "parse" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const alloc = std.testing.allocator;
    inline for (parse_test_cases) |case| {
        const parsed = try parse_vim.parse_key_events(alloc, case[0]);
        defer alloc.free(parsed);
        const expected: []const []const u8 = case[1];
        const actual: []const KeyEvent = parsed;
        try expectEqual(expected.len, actual.len);
        for (expected, 0..) |expected_event, i| {
            try std.testing.expectFmt(expected_event, "{f}", .{actual[i]});
        }
    }
}

const match_test_cases = .{
    //input, binding, expected_result
    .{ "j", "j", .matched },
    .{ "j", "jk", .match_possible },
    .{ "kjk", "jk", .match_impossible },
    .{ "k<C-v>", "<C-x><C-c>", .match_impossible },
    .{ "<C-x>c", "<C-x><C-c>", .match_impossible },
    .{ "<C-x><C-c>", "<C-x><C-c>", .matched },
    .{ "<C-x><A-a>", "<C-x><A-a><Tab>", .match_possible },
    .{ "<C-o>", "<C-o>", .matched },
    .{ "<S-'><S-->dd", "<S-'><S-->dd", .matched },
    .{ "<S-'><S-->dd", "<S-'><S-->da", .match_impossible },
    .{ ":", ":", .matched },
    .{ ":", ";", .match_impossible },
};

test "match" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const alloc = std.testing.allocator;
    inline for (match_test_cases) |case| {
        const events = try parse_vim.parse_key_events(alloc, case[0]);
        defer alloc.free(events);
        const binding: Binding = .{
            .key_events = try parse_vim.parse_key_events(alloc, case[1]),
            .commands = &[_]Command{},
        };
        defer alloc.free(binding.key_events);

        try expectEqual(case[2], binding.match(events));
    }
}

test "json" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var hints_cache: BindingSet.HintsCache = .{ .allocator = std.testing.allocator };
    var bindings: BindingSet = .{ .name = "test", .config_section = "test_section", .hints_cache = &hints_cache };
    _ = try bindings.process_key_event(input.KeyEvent.from_key('j'));
    _ = try bindings.process_key_event(input.KeyEvent.from_key('k'));
    _ = try bindings.process_key_event(input.KeyEvent.from_key('g'));
    _ = try bindings.process_key_event(input.KeyEvent.from_key('i'));
    _ = try bindings.process_key_event(input.KeyEvent.from_key_mods('i', input.mod.ctrl));
}

fn reset_namespaces_for_test() void {
    state().namespaces.clearRetainingCapacity();
    state().builtin_namespaces.clearRetainingCapacity();
    state().current_namespace = null;
}

fn load_test_namespace(name: []const u8, json: []const u8) !*const Namespace {
    const allocator = namespace_allocator();
    const namespace = try Namespace.load_parsed(allocator, name, name, json, false, null);
    try state().namespaces.put(allocator, try allocator.dupe(u8, name), namespace);
    return state().namespaces.getPtr(name).?;
}

fn test_command_for(bs: *const BindingSet, key_string: []const u8) !?[]const u8 {
    const allocator = std.testing.allocator;
    const want = try parse_flow.parse_key_events(allocator, key_string);
    defer allocator.free(want);
    for (bs.press.items) |b| {
        if (b.key_events.len != want.len) continue;
        var matched = true;
        for (b.key_events, want) |a, e| if (!Binding.keyevents_eql(a, e)) {
            matched = false;
            break;
        };
        if (matched) return if (b.commands.len > 0) b.commands[0].command else null;
    }
    return null;
}

fn reset_global_bindings_for_test() void {
    while (state().global_bindings.items.len > 0)
        remove_global_binding(state().global_bindings.items[0].id);
    state().current_sequence.clearRetainingCapacity();
    state().current_sequence_egc.clearRetainingCapacity();
}

fn test_bindings(comptime json: []const u8) !BindingSet {
    reset_namespaces_for_test();
    const namespace = try load_test_namespace("tglobal",
        \\{ "settings": { "no_defaults": true },
    ++ json ++
        \\}
    );
    return namespace.get_mode("normal").?.*;
}

fn feed(bs: *const BindingSet, keys: []const u8) !?[]const u8 {
    const events = try parse_flow.parse_key_events(std.testing.allocator, keys);
    defer std.testing.allocator.free(events);
    var last: ?[]const u8 = null;
    for (events) |event| {
        last = null;
        if (try bs.process_key_event(event)) |binding| {
            last = binding.commands[0].command;
            state().current_sequence.clearRetainingCapacity();
            state().current_sequence_egc.clearRetainingCapacity();
        }
    }
    return last;
}

test "ignore_alt_text_modifiers matches the layout text" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["(", "paren"], ["{", "brace"], ["[", "bracket"], ["8", "eight"],
        \\    ["alt+X", "alt_x"], ["alt+!", "alt_bang"]
        \\  ]}
    );
    reset_global_bindings_for_test();
    defer reset_global_bindings_for_test();
    const previous_mode = state().mode_flag;
    defer state().mode_flag = previous_mode;
    state().mode_flag = .ignore_alt_text_modifiers;

    const Case = struct { event: KeyEvent, command: []const u8, egc: []const u8 };
    const cases = [_]Case{
        .{ .event = KeyEvent.from_message(1, '8', '(', "{", input.mod.alt | input.mod.shift), .command = "brace", .egc = "{" },
        .{ .event = KeyEvent.from_message(1, '8', '8', "[", input.mod.alt), .command = "bracket", .egc = "[" },
        .{ .event = KeyEvent.from_message(1, '8', '(', "(", input.mod.shift), .command = "paren", .egc = "(" },
        .{ .event = KeyEvent.from_message(1, '8', '8', "8", 0), .command = "eight", .egc = "8" },
        .{ .event = KeyEvent.from_message(1, 'x', 'X', "X", input.mod.alt | input.mod.shift), .command = "alt_x", .egc = "" },
        .{ .event = KeyEvent.from_message(1, '1', '!', "", input.mod.alt | input.mod.shift), .command = "alt_bang", .egc = "" },
    };
    for (cases) |case| {
        reset_global_bindings_for_test();
        const binding = try bs.process_key_event(case.event);
        try std.testing.expectEqualStrings(case.command, binding.?.commands[0].command);
        try std.testing.expectEqualStrings(case.egc, state().current_sequence_egc.items);
    }
}

test "ignore_alt_text_modifiers_ghostty matches the layout text" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["(", "paren"], ["{", "brace"], ["[", "bracket"], ["!", "bang"], ["8", "eight"],
        \\    ["alt+x", "alt_x"], ["alt+X", "alt_X"], ["alt+!", "alt_bang"]
        \\  ]}
    );
    reset_global_bindings_for_test();
    defer reset_global_bindings_for_test();
    const previous_mode = state().mode_flag;
    defer state().mode_flag = previous_mode;
    state().mode_flag = .ignore_alt_text_modifiers_ghostty;

    const Case = struct { event: KeyEvent, command: ?[]const u8, egc: []const u8 };
    const cases = [_]Case{
        .{ .event = KeyEvent.from_message(1, '8', '{', "{", input.mod.alt | input.mod.shift), .command = "brace", .egc = "{" },
        .{ .event = KeyEvent.from_message(1, '8', '(', "{", input.mod.alt | input.mod.shift), .command = "brace", .egc = "{" },
        .{ .event = KeyEvent.from_message(1, '8', '8', "[", input.mod.alt), .command = "bracket", .egc = "[" },
        .{ .event = KeyEvent.from_message(1, '8', '(', "(", input.mod.shift), .command = "paren", .egc = "(" },
        .{ .event = KeyEvent.from_message(1, '8', '8', "8", 0), .command = "eight", .egc = "8" },
        .{ .event = KeyEvent.from_message(1, 'x', 'x', "x", input.mod.alt), .command = "alt_x", .egc = "" },
        .{ .event = KeyEvent.from_message(1, 'x', 'X', "X", input.mod.alt | input.mod.shift), .command = "alt_X", .egc = "" },
        // caps lock keeps alt, but alt+x does not match caps lock in any mode
        .{ .event = KeyEvent.from_message(1, 'x', 'x', "X", input.mod.alt | input.mod.caps_lock), .command = null, .egc = "" },
        // caps lock and shift together give lowercase text on Linux and Windows
        .{ .event = KeyEvent.from_message(1, 'x', 'X', "x", input.mod.alt | input.mod.shift | input.mod.caps_lock), .command = "alt_X", .egc = "" },
        .{ .event = KeyEvent.from_message(1, '1', '!', "", input.mod.alt | input.mod.shift), .command = "alt_bang", .egc = "" },
        // the cost of this mode: alt+shift symbols with text are typed, not bound
        .{ .event = KeyEvent.from_message(1, '1', '!', "!", input.mod.alt | input.mod.shift), .command = "bang", .egc = "!" },
    };
    for (cases) |case| {
        reset_global_bindings_for_test();
        const binding = try bs.process_key_event(case.event);
        if (case.command) |expected|
            try std.testing.expectEqualStrings(expected, binding.?.commands[0].command)
        else
            try std.testing.expect(binding == null);
        try std.testing.expectEqualStrings(case.egc, state().current_sequence_egc.items);
    }
}

test "global keybind fires when the mode has no match" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+a", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_global", "", "", "");

    try std.testing.expectEqualStrings("cmd_mode", (try feed(&bs, "ctrl+a")).?);
    try std.testing.expectEqualStrings("cmd_global", (try feed(&bs, "ctrl+alt+a ctrl+alt+g")).?);
}

test "mode keybind wins over a global on the same keys" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+alt+a ctrl+alt+g", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_global", "", "", "");

    try std.testing.expectEqualStrings("cmd_mode", (try feed(&bs, "ctrl+alt+a ctrl+alt+g")).?);
}

test "a live mode prefix defers the global until the mode chord dies" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+alt+a ctrl+alt+x", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_global", "", "", "");

    try std.testing.expectEqualStrings("cmd_mode", (try feed(&bs, "ctrl+alt+a ctrl+alt+x")).?);
    try std.testing.expectEqualStrings("cmd_global", (try feed(&bs, "ctrl+alt+a ctrl+alt+g")).?);
}

test "a global prefix keeps the sequence open" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+a", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_global", "", "", "");

    // the mode cannot match ctrl+alt+a, but the global still can: the
    // sequence must survive for the second key to complete it
    try expectEqual(@as(?[]const u8, null), try feed(&bs, "ctrl+alt+a"));
    try expectEqual(@as(usize, 1), state().current_sequence.items.len);
    try std.testing.expectEqualStrings("cmd_global", (try feed(&bs, "ctrl+alt+g")).?);
}

test "an unmatched key still terminates the sequence" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+a", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_global", "", "", "");

    try expectEqual(@as(?[]const u8, null), try feed(&bs, "ctrl+b"));
    try expectEqual(@as(usize, 0), state().current_sequence.items.len);
}

test "remove_global_binding only removes its own id" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+a", "cmd_mode"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    const one = try add_global_binding("ctrl+alt+a ctrl+alt+g", "cmd_one", "", "", "");
    _ = try add_global_binding("ctrl+alt+a ctrl+alt+h", "cmd_two", "", "", "");

    remove_global_binding(one);
    remove_global_binding(one); // removing twice is a no-op
    remove_global_binding(9999); // as is removing an unknown id

    try expectEqual(@as(?[]const u8, null), try feed(&bs, "ctrl+alt+a ctrl+alt+g"));
    try std.testing.expectEqualStrings("cmd_two", (try feed(&bs, "ctrl+alt+a ctrl+alt+h")).?);
}

test "a global may not start on a text producing key" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();
    try std.testing.expectError(error.ShadowsInsertMode, add_global_binding("g g", "cmd_global", "", "", ""));
    try std.testing.expectError(error.ShadowsInsertMode, add_global_binding("shift+g", "cmd_global", "", "", ""));
    try std.testing.expectError(error.InvalidKeybind, add_global_binding("ctrl+nonsense", "cmd_global", "", "", ""));
    try expectEqual(@as(usize, 0), state().global_bindings.items.len);
}

test "keybind definition with a description" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    [["ctrl+alt+n", "Open new flow window"], ["shell_execute_log", "flow-gui", "{{project}}"]],
        \\    ["ctrl+a", "cmd_plain"]
        \\  ]}
    );
    defer reset_global_bindings_for_test();
    reset_global_bindings_for_test();

    const described = try find_binding(&bs, "ctrl+alt+n");
    try std.testing.expectEqualStrings("shell_execute_log", described.commands[0].command);
    try std.testing.expectEqualStrings("Open new flow window", described.description);

    const plain = try find_binding(&bs, "ctrl+a");
    try std.testing.expectEqualStrings("cmd_plain", plain.commands[0].command);
    try std.testing.expectEqualStrings("", plain.description);

    // a global binding carries its own description
    const id = try add_global_binding("ctrl+alt+a ctrl+alt+g", "terminal_new", "", "Tig (all)", "profile/Tig (all)");
    defer remove_global_binding(id);
    const bindings = try with_global_bindings(std.testing.allocator, &.{}, null, .all);
    defer std.testing.allocator.free(bindings);
    try std.testing.expectEqual(@as(usize, 1), bindings.len);
    try std.testing.expectEqualStrings("Tig (all)", bindings[0].description);
    try std.testing.expectEqualStrings("profile/Tig (all)", bindings[0].source_info.mode);
}

fn find_binding(bs: *const BindingSet, key_string: []const u8) !Binding {
    const want = try parse_flow.parse_key_events(std.testing.allocator, key_string);
    defer std.testing.allocator.free(want);
    for (bs.press.items) |b| if (b.key_events.len == want.len) {
        var matched = true;
        for (b.key_events, want) |a, e| if (!Binding.keyevents_eql(a, e)) {
            matched = false;
            break;
        };
        if (matched) return b;
    };
    return error.BindingNotFound;
}

test "keybind custom namespace inheritance chain" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    // synthetic base: project binds ctrl+x -> projX; normal inherits project and
    // overrides ctrl+x -> normX. no_defaults keeps it from pulling in builtin flow.
    _ = try load_test_namespace("tbase",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "project": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["ctrl+a", "cmd_pA"],
        \\    ["ctrl+x", "cmd_projX"]
        \\  ]},
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "inherit": "project", "press": [
        \\    ["ctrl+n", "cmd_nN"],
        \\    ["ctrl+x", "cmd_normX"]
        \\  ]}
        \\}
    );
    const custom = try load_test_namespace("tcustom",
        \\{
        \\  "settings": { "inherit": "tbase" },
        \\  "project": { "press": [ ["ctrl+y", "cmd_userY"] ] },
        \\  "normal": { "inherit": "project", "press": [ ["ctrl+n", "cmd_userN"] ] }
        \\}
    );

    const normal = custom.get_mode("normal").?;
    // chain: custom.normal -> custom.project(own) -> base.normal(resolved) -> base.project
    // base.normal beats base.project for ctrl+x:
    try std.testing.expectEqualStrings("cmd_normX", (try test_command_for(normal, "ctrl+x")).?);
    // user's project addition routes into normal:
    try std.testing.expectEqualStrings("cmd_userY", (try test_command_for(normal, "ctrl+y")).?);
    // base project binding reaches normal:
    try std.testing.expectEqualStrings("cmd_pA", (try test_command_for(normal, "ctrl+a")).?);
    // user override of a base normal binding wins:
    try std.testing.expectEqualStrings("cmd_userN", (try test_command_for(normal, "ctrl+n")).?);
    // settings inherited from base.normal:
    try std.testing.expect(normal.syntax == .flow);
    try std.testing.expect(normal.on_match_failure == .ignore);

    // project mode active: ctrl+x resolves to the project binding, not normal's override
    const project = custom.get_mode("project").?;
    try std.testing.expectEqualStrings("cmd_projX", (try test_command_for(project, "ctrl+x")).?);
}

test "keybind omitted mode inherits keybinds and settings" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    _ = try load_test_namespace("tbase2",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "normal": { "syntax": "flow", "press": [ ["ctrl+n", "cmd_n"] ] },
        \\  "insert": { "syntax": "flow", "name": "INS", "cursor": "beam", "line_numbers": "absolute",
        \\    "init_command": ["pause_undo_history"], "deinit_command": ["resume_undo_history"],
        \\    "press": [ ["ctrl+w", "cmd_delword"] ] }
        \\}
    );
    // custom omits "insert" entirely
    const custom = try load_test_namespace("tcustom2",
        \\{ "settings": { "inherit": "tbase2" }, "normal": { "press": [] } }
    );
    const insert = custom.get_mode("insert").?;
    // keybinds inherited
    try std.testing.expectEqualStrings("cmd_delword", (try test_command_for(insert, "ctrl+w")).?);
    // settings inherited (everything except syntax)
    try std.testing.expectEqualStrings("INS", insert.name);
    try std.testing.expect(insert.cursor_shape.? == .beam);
    try std.testing.expect(insert.line_numbers == .absolute);
    try std.testing.expect(insert.init_command != null);
    try std.testing.expect(insert.deinit_command != null);
}

test "keybind <<builtin>> resolution and remove-to-inherit" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    // a custom "flow" that shadows the builtin and inherits it; only declares "normal"
    const custom = try load_test_namespace("flow",
        \\{
        \\  "settings": { "inherit": "<<builtin>>" },
        \\  "normal": { "press": [] }
        \\}
    );
    // empty normal still yields builtin flow.normal (which inherits project): ctrl+o -> open_file
    const normal = custom.get_mode("normal").?;
    try std.testing.expectEqualStrings("open_file", (try test_command_for(normal, "ctrl+o")).?);
    // a mode absent from the custom file is inherited wholesale from the builtin
    const project = custom.get_mode("project").?;
    try std.testing.expectEqualStrings("open_file", (try test_command_for(project, "ctrl+o")).?);
}

test "unbind drops an inherited binding and leaves the sequence free as a prefix" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const namespace = try load_test_namespace("tunbind",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "normal": { "syntax": "flow", "press": [
        \\    ["g", "open_gui_config"],
        \\    ["c", "open_config"]
        \\  ]},
        \\  "derived": { "syntax": "flow", "inherit": "normal", "press": [
        \\    ["g", "unbind"],
        \\    ["g g", "home_menu_top"]
        \\  ]}
        \\}
    );
    const derived = namespace.get_mode("derived").?;
    try std.testing.expect((try test_command_for(derived, "g")) == null);
    try std.testing.expectEqualStrings("home_menu_top", (try test_command_for(derived, "g g")).?);
    // unrelated inherited bindings are untouched
    try std.testing.expectEqualStrings("open_config", (try test_command_for(derived, "c")).?);
}

test "unbind blocks a binding inherited from the builtin fallback" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const custom = try load_test_namespace("flow",
        \\{
        \\  "settings": { "inherit": "<<builtin>>" },
        \\  "home": { "press": [["c", "unbind"]] }
        \\}
    );
    const home = custom.get_mode("home").?;
    try std.testing.expect((try test_command_for(home, "c")) == null);
    // the rest of the builtin mode still comes through
    try std.testing.expectEqualStrings("toggle_input_mode", (try test_command_for(home, "f4")).?);
}

test "unbind frees a builtin terminal key for the terminal application" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const builtin_ns = try get_or_load_builtin_namespace("flow");
    try std.testing.expectEqualStrings("toggle_fullscreen", (try test_command_for(builtin_ns.get_mode("terminal").?, "f11")).?);
    reset_namespaces_for_test();
    const custom = try load_test_namespace("flow",
        \\{
        \\  "settings": { "inherit": "<<builtin>>" },
        \\  "terminal": { "press": [["f11", "unbind"]] }
        \\}
    );
    const terminal = custom.get_mode("terminal").?;
    try std.testing.expect((try test_command_for(terminal, "f11")) == null);
    try std.testing.expect(terminal.on_match_failure == .nothing);
    try std.testing.expectEqualStrings("toggle_fullwindow_panel", (try test_command_for(terminal, "shift+f11")).?);
}

const source_test_flow =
    \\{
    \\  "project": { "press": [["ctrl+p", "project_cmd"]] },
    \\  "normal": { "inherit": "project", "press": [["ctrl+n", "normal_cmd"]] },
    \\  "mini_editor": { "inherit": "project", "press": [["ctrl+e", "mini_editor_cmd"]] },
    \\  "mini/find_in_files": { "inherit": "mini_editor", "press": [
    \\    ["ctrl+f", "flow_find_cmd"],
    \\    ["ctrl+g", "flow_shadowed_cmd"],
    \\    ["ctrl+u", "flow_unbound_cmd"]
    \\  ]},
    \\  "mini/flow_only": { "inherit": "mini_editor", "press": [["ctrl+o", "flow_only_cmd"]] }
    \\}
;

fn source_test_helix(comptime settings: []const u8) []const u8 {
    return "{" ++ settings ++
        \\  "normal": { "press": [["ctrl+h", "helix_normal_cmd"]] },
        \\  "insert": { "press": [["ctrl+i", "insert_cmd"]], "inherit_breakout": [["ctrl+x", "normal"]] },
        \\  "mini/find_in_files": { "press": [
        \\    ["ctrl+j", "helix_find_cmd"],
        \\    ["ctrl+g", "helix_shadow_cmd"],
        \\    ["ctrl+u", "unbind"]
        \\  ]},
        \\  "mini/helix_only": { "press": [["ctrl+k", "helix_only_cmd"]] }
        \\}
    ;
}

fn test_find_binding(bs: *const BindingSet, key_string: []const u8) !?Binding {
    const want = try parse_flow.parse_key_events(std.testing.allocator, key_string);
    defer std.testing.allocator.free(want);
    for (bs.press.items) |b| {
        if (b.key_events.len != want.len) continue;
        var matched = true;
        for (b.key_events, want) |a, e| if (!Binding.keyevents_eql(a, e)) {
            matched = false;
            break;
        };
        if (matched) return b;
    }
    return null;
}

fn expect_source(bs: *const BindingSet, key_string: []const u8, expected: []const u8) !void {
    const binding = (try test_find_binding(bs, key_string)) orelse return error.TestBindingNotFound;
    try std.testing.expectEqualStrings(expected, binding.source_info.mode);
}

fn expect_mode_commands(bs: *const BindingSet, expected: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const bindings = try bs.get_bindings(allocator, .all, .mode);
    defer allocator.free(bindings);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    for (bindings) |b| try names.append(allocator, b.commands[0].command);
    try std.testing.expectEqualDeep(expected, names.items);
}

fn test_source_info(comptime settings: []const u8) !void {
    reset_namespaces_for_test();
    _ = try load_test_namespace("flow", source_test_flow);
    const helix = try load_test_namespace("helix", comptime source_test_helix(settings));

    const find = helix.get_mode("mini/find_in_files").?;
    try expect_source(find, "ctrl+j", "helix/mini/find_in_files");
    try expect_source(find, "ctrl+f", "flow/mini/find_in_files");
    try expect_source(find, "ctrl+e", "flow/mini_editor");
    try expect_source(find, "ctrl+p", "flow/project");
    try expect_mode_commands(find, &.{ "helix_find_cmd", "helix_shadow_cmd", "flow_find_cmd" });

    try expect_mode_commands(helix.get_mode("mini/flow_only").?, &.{"flow_only_cmd"});
    try expect_mode_commands(helix.get_mode("mini/helix_only").?, &.{"helix_only_cmd"});

    const insert = helix.get_mode("insert").?;
    try expect_source(insert, "ctrl+x ctrl+h", "helix/normal");
    try expect_mode_commands(insert, &.{"insert_cmd"});
}

test "source_info and mode bindings with an implicit fallback namespace" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    try test_source_info("");
}

test "source_info and mode bindings with inherited settings" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    try test_source_info(
        \\  "settings": { "inherit": "flow" },
    );
}

test "source_info mode_name" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    try std.testing.expectEqualStrings("mini/find", (SourceInfo{ .mode = "flow/mini/find" }).mode_name());
    try std.testing.expectEqualStrings("normal", (SourceInfo{ .mode = "flow/normal" }).mode_name());
    try std.testing.expectEqualStrings("", (SourceInfo{}).mode_name());
}

test "hints texts use the first binding of the command" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const namespace = try load_test_namespace("thints",
        \\{ "settings": { "no_defaults": true },
        \\  "normal": { "press": [
        \\    ["alt+f1", "toggle_keybind_hints"],
        \\    ["ctrl+?", "toggle_keybind_hints"],
        \\    ["shift+f1", "scroll_keybind_hints"],
        \\    ["ctrl+alt+?", "scroll_keybind_hints"],
        \\    ["shift+alt+f1", "toggle_keybind_hints_details"]
        \\  ]}
        \\}
    );
    const normal = namespace.get_mode("normal").?;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "press {f}", .{key_event_sequence_fmt(normal.press.items[0].key_events)}),
        namespace.toggle_hints_text,
    );
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "press {f}", .{key_event_sequence_fmt(normal.press.items[2].key_events)}),
        namespace.scroll_hints_text,
    );
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "{f}", .{key_event_sequence_fmt(normal.press.items[0].key_events)}),
        namespace.toggle_hints_key,
    );
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buf, "{f}", .{key_event_sequence_fmt(normal.press.items[4].key_events)}),
        namespace.toggle_details_hints_key,
    );
}

test "source_info file and line" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const namespace = try load_test_namespace("tlines",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "base": {
        \\    "press": [
        \\      ["ctrl+b", "base_cmd"]
        \\    ]
        \\  },
        \\  "normal": {
        \\    "inherit": "base",
        \\    "inherit_prefix": [["ctrl+x", "base"]],
        \\    "press": [
        \\      ["ctrl+a", "a_cmd"],
        \\      [["ctrl+d", "described"], "d_cmd"],
        \\
        \\      ["ctrl+m", ["m_cmd"], ["m2_cmd", 1]]
        \\    ],
        \\    "release": [
        \\      ["ctrl+r", "r_cmd"]
        \\    ]
        \\  }
        \\}
    );
    const normal = namespace.get_mode("normal").?;
    const expected = [_]struct { []const u8, []const u8, usize }{
        .{ "ctrl+a", "tlines/normal", 12 },
        .{ "ctrl+d", "tlines/normal", 13 },
        .{ "ctrl+m", "tlines/normal", 15 },
        .{ "ctrl+b", "tlines/base", 5 },
    };
    for (expected) |e| {
        const binding = (try test_find_binding(normal, e[0])) orelse return error.TestBindingNotFound;
        try std.testing.expectEqualStrings(e[1], binding.source_info.mode);
        try std.testing.expectEqualStrings("tlines", binding.source_info.file);
        try std.testing.expectEqual(e[2], binding.source_info.line);
    }
    try std.testing.expectEqual(@as(usize, 18), normal.release.items[0].source_info.line);
}

test "binding filters" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const saved = state().filter_options;
    defer state().filter_options = saved;
    state().filter_options = .{ .os = .linux, .ui = .gui };
    const namespace = try load_test_namespace("tfilter",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "base": { "press": [
        \\    ["ctrl+n", "base_n"],
        \\    ["ctrl+o", "base_o"]
        \\  ]},
        \\  "normal": {
        \\    "inherit": "base",
        \\    "press": [
        \\      [{}, "ctrl+a", "empty_filter"],
        \\      [{"os": "linux"}, "ctrl+b", "os_string"],
        \\      [{"os": "macos"}, "ctrl+c", "os_other"],
        \\      [{"os": ["freebsd", "linux"]}, "ctrl+d", "os_array"],
        \\      [{"os": ["macos", "windows"]}, "ctrl+e", "os_array_other"],
        \\      [{"os": "linux", "ui": "gui"}, ["ctrl+f", "described"], "both_keys"],
        \\      [{"os": "linux", "ui": "tui"}, "ctrl+g", "both_keys_other"],
        \\      [{"ui": ["tui", "gui"]}, "ctrl+h", ["multi_a"], ["multi_b", 1]],
        \\      [{"platform": "linux"}, "ctrl+i", "unknown_key"],
        \\      [{"os": "linuks"}, "ctrl+j", "unknown_value"],
        \\      [{"os": ["linux", "linuks"]}, "ctrl+k", "unknown_value_in_array"],
        \\      [{"os": 1}, "ctrl+l", "bad_type"],
        \\      [{"os": "macos"}, "ctrl+m"],
        \\      ["ctrl+p", "plain"],
        \\      [{"os": "linux"}, "ctrl+n", "unbind"],
        \\      [{"os": "macos"}, "ctrl+o", "unbind"]
        \\    ]
        \\  }
        \\}
    );
    const normal = namespace.get_mode("normal").?;
    const present = [_]struct { []const u8, []const u8 }{
        .{ "ctrl+a", "empty_filter" },
        .{ "ctrl+b", "os_string" },
        .{ "ctrl+d", "os_array" },
        .{ "ctrl+f", "both_keys" },
        .{ "ctrl+h", "multi_a" },
        .{ "ctrl+p", "plain" },
        .{ "ctrl+o", "base_o" },
    };
    for (present) |e| try std.testing.expectEqualStrings(e[1], (try test_command_for(normal, e[0])) orelse return error.TestBindingNotFound);
    for ([_][]const u8{ "ctrl+c", "ctrl+e", "ctrl+g", "ctrl+i", "ctrl+j", "ctrl+k", "ctrl+l", "ctrl+m", "ctrl+n" }) |key|
        try std.testing.expect((try test_command_for(normal, key)) == null);

    const described = (try test_find_binding(normal, "ctrl+f")).?;
    try std.testing.expectEqualStrings("described", described.description);
    try std.testing.expectEqual(@as(usize, 2), (try test_find_binding(normal, "ctrl+h")).?.commands.len);
    try std.testing.expectEqual(@as(usize, 11), (try test_find_binding(normal, "ctrl+b")).?.source_info.line);
}

test "builtin macOS bindings load only for os macos" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const saved = state().filter_options;
    defer state().filter_options = saved;
    const keys = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "project", "super+v", "system_paste" },
        .{ "normal", "super+c", "copy" },
        .{ "normal", "super+Z", "redo" },
        .{ "normal", "super+]", "indent_no_tabstop" },
        .{ "select", "super+[", "unindent" },
        .{ "select", "super+x", "cut" },
        .{ "mini_editor", "super+a", "mini_editor_select_all" },
        .{ "panel", "super+w", "panel_tab_close" },
        .{ "project", "super+alt+down", "focus_panel" },
        .{ "project", "super+alt+right", "focus_next_split" },
        .{ "panel", "super+alt+up", "panel_unfocus" },
        .{ "panel", "super+alt+left", "panel_focus_prev_group" },
        .{ "terminal", "super+alt+right", "panel_focus_next_group" },
        .{ "terminal", "super+alt+up", "unfocus_terminal" },
        .{ "project", "super+}", "next_tab" },
        .{ "panel", "super+{", "panel_tab_prev" },
        .{ "terminal", "super+}", "panel_tab_next" },
        .{ "terminal", "super+`", "terminal_next_vt" },
        .{ "project", "super+ctrl+up", "grow_panel" },
        .{ "panel", "super+ctrl+down", "shrink_panel" },
        .{ "terminal", "super+ctrl+up", "grow_panel" },
    };
    for ([_]std.Target.Os.Tag{ .macos, .linux }) |os| {
        reset_namespaces_for_test();
        state().filter_options = .{ .os = os, .ui = .gui };
        const namespace = try get_or_load_builtin_namespace("flow");
        for (keys) |e| {
            const mode_bindings = namespace.get_mode(e[0]) orelse return error.TestModeNotFound;
            const found = try test_command_for(mode_bindings, e[1]);
            if (os == .macos)
                try std.testing.expectEqualStrings(e[2], found orelse return error.TestBindingNotFound)
            else
                try std.testing.expect(found == null);
        }
    }
}

test "macOS cmd bindings match the key events of the macOS GUI" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const saved = state().filter_options;
    defer state().filter_options = saved;
    reset_namespaces_for_test();
    state().filter_options = .{ .os = .macos, .ui = .gui };
    const namespace = try get_or_load_builtin_namespace("flow");
    const super = input.mod.super;
    const super_shift = input.mod.super | input.mod.shift;
    // mode, key, key as sent (shifted if shift is held), mods, command
    // the GUI sends the key as text, or no text
    const cases = [_]struct { []const u8, input.Key, input.Key, input.Mods, []const u8 }{
        .{ "project", ']', '}', super_shift, "next_tab" },
        .{ "project", '[', '{', super_shift, "previous_tab" },
        .{ "normal", 'z', 'Z', super_shift, "redo" },
        .{ "normal", ']', ']', super, "indent_no_tabstop" },
        .{ "select", '[', '[', super, "unindent" },
        .{ "panel", ']', '}', super_shift, "panel_tab_next" },
        .{ "terminal", '[', '{', super_shift, "panel_tab_prev" },
        .{ "terminal", '`', '~', super_shift, "terminal_previous_vt" },
    };
    for (cases) |c| for ([_]bool{ true, false }) |with_text| {
        var text_buf: [4]u8 = undefined;
        const text = if (with_text) text_buf[0..try std.unicode.utf8Encode(c[2], &text_buf)] else "";
        const event = input.KeyEvent.from_message(input.event.press, c[1], c[2], text, c[3]);
        const mode_bindings = namespace.get_mode(c[0]) orelse return error.TestModeNotFound;
        const found = for (mode_bindings.press.items) |b| {
            if (b.key_events.len == 1 and Binding.keyevents_eql(b.key_events[0], event)) break b.commands[0].command;
        } else return error.TestBindingNotFound;
        try std.testing.expectEqualStrings(c[4], found);
    };
}

test "binding filters follow the filter options" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    reset_namespaces_for_test();
    const saved = state().filter_options;
    defer state().filter_options = saved;
    state().filter_options = .{ .os = .macos, .ui = .tui };
    const namespace = try load_test_namespace("tfilter_macos",
        \\{
        \\  "settings": { "no_defaults": true },
        \\  "normal": { "press": [
        \\    [{"os": "macos"}, "super+v", "mac_paste"],
        \\    [{"os": "linux"}, "super+c", "linux_copy"],
        \\    [{"ui": "gui"}, "super+t", "gui_only"]
        \\  ]}
        \\}
    );
    const normal = namespace.get_mode("normal").?;
    try std.testing.expectEqualStrings("mac_paste", (try test_command_for(normal, "super+v")).?);
    try std.testing.expect((try test_command_for(normal, "super+c")) == null);
    try std.testing.expect((try test_command_for(normal, "super+t")) == null);
}

test "mouse command fields load per mode" {
    const test_session = try TestSession.begin();
    defer test_session.end();
    const bs = try test_bindings(
        \\ "normal": { "mouse_click": "click_cmd", "mouse_drag": "drag_cmd", "press": [] }
    );
    try std.testing.expectEqualStrings("click_cmd", bs.mouse.click.?);
    try std.testing.expectEqualStrings("drag_cmd", bs.mouse.drag.?);
    try std.testing.expect(bs.mouse.double_click == null);
    try std.testing.expect(bs.mouse.triple_click == null);
}

test "two sessions keep separate key sequences and integer arguments" {
    const first = try TestSession.begin();
    var bs = try test_bindings(
        \\  "normal": { "syntax": "flow", "on_match_failure": "ignore", "press": [
        \\    ["g g", "goto_top"]
        \\  ]}
    );
    try std.testing.expectEqual(null, try feed(&bs, "g"));
    set_integer_argument(3);
    try std.testing.expectEqual(1, state().current_sequence.items.len);

    const second = try TestSession.begin();
    try std.testing.expectEqual(0, state().current_sequence.items.len);
    try std.testing.expectEqual(null, current_integer_argument());
    second.end();

    try std.testing.expectEqual(1, state().current_sequence.items.len);
    try std.testing.expectEqual(3, current_integer_argument());
    try std.testing.expectEqualStrings("goto_top", (try feed(&bs, "g")).?);
    first.end();
}

const TestSession = struct {
    session: *SessionContext,
    previous: ?*SessionContext,

    fn begin() !TestSession {
        const session = try SessionContext.create(std.testing.allocator);
        return .{ .session = session, .previous = SessionContext.enter(session) };
    }

    fn end(self: TestSession) void {
        self.session.destroy();
        _ = SessionContext.enter(self.previous);
    }
};
