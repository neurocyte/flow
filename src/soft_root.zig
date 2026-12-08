const std = @import("std");
pub const hard_root = @import("root");

pub const root = struct {
    pub const version = if (@hasDecl(hard_root, "version")) hard_root.version else dummy.version;
    pub const version_number = if (@hasDecl(hard_root, "version_number")) hard_root.version_number else dummy.version_number;
    pub const version_info = if (@hasDecl(hard_root, "version_info")) hard_root.version_info else dummy.version_info;
    pub const application_name = if (@hasDecl(hard_root, "application_name")) hard_root.application_name else dummy.application_name;
    pub const application_title = if (@hasDecl(hard_root, "application_title")) hard_root.application_title else dummy.application_title;
    pub const application_subtext = if (@hasDecl(hard_root, "application_subtext")) hard_root.application_subtext else dummy.application_subtext;

    pub const get_init = if (@hasDecl(hard_root, "get_init")) hard_root.get_init else dummy.get_init;
    pub const get_io = if (@hasDecl(hard_root, "get_io")) hard_root.get_io else dummy.get_io;
    pub const get_now = if (@hasDecl(hard_root, "get_now")) hard_root.get_now else dummy.get_now;
    pub const get_state_dir = if (@hasDecl(hard_root, "get_state_dir")) hard_root.get_state_dir else dummy.get_state_dir;
    pub const get_cache_dir = if (@hasDecl(hard_root, "get_cache_dir")) hard_root.get_cache_dir else dummy.get_cache_dir;
    pub const get_pid = if (@hasDecl(hard_root, "get_pid")) hard_root.get_pid else dummy.get_pid;
    pub const local_timezone = if (@hasDecl(hard_root, "local_timezone")) hard_root.local_timezone else dummy.local_timezone;
    pub const default_screenshot_path = if (@hasDecl(hard_root, "default_screenshot_path")) hard_root.default_screenshot_path else dummy.default_screenshot_path;
    pub const get_config_dir = if (@hasDecl(hard_root, "get_config_dir")) hard_root.get_config_dir else dummy.get_config_dir;
    pub const write_config_to_writer = if (@hasDecl(hard_root, "write_config_to_writer")) hard_root.write_config_to_writer else dummy.write_config_to_writer;
    pub const write_config_to_writer_no_header = if (@hasDecl(hard_root, "write_config_to_writer_no_header")) hard_root.write_config_to_writer_no_header else dummy.write_config_to_writer_no_header;
    pub const write_non_default_config_to_writer = if (@hasDecl(hard_root, "write_non_default_config_to_writer")) hard_root.write_non_default_config_to_writer else dummy.write_non_default_config_to_writer;
    pub const record_loaded_file = if (@hasDecl(hard_root, "record_loaded_file")) hard_root.record_loaded_file else dummy.record_loaded_file;
    pub const write_loaded_files_to_writer = if (@hasDecl(hard_root, "write_loaded_files_to_writer")) hard_root.write_loaded_files_to_writer else dummy.write_loaded_files_to_writer;
    pub const parse_text_config_file = if (@hasDecl(hard_root, "parse_text_config_file")) hard_root.parse_text_config_file else dummy.parse_text_config_file;
    pub const list_keybind_namespaces = if (@hasDecl(hard_root, "list_keybind_namespaces")) hard_root.list_keybind_namespaces else dummy.list_keybind_namespaces;
    pub const read_keybind_namespace = if (@hasDecl(hard_root, "read_keybind_namespace")) hard_root.read_keybind_namespace else dummy.read_keybind_namespace;
    pub const write_keybind_namespace = if (@hasDecl(hard_root, "write_keybind_namespace")) hard_root.write_keybind_namespace else dummy.write_keybind_namespace;
    pub const get_keybind_namespace_file_name = if (@hasDecl(hard_root, "get_keybind_namespace_file_name")) hard_root.get_keybind_namespace_file_name else dummy.get_keybind_namespace_file_name;
    pub const get_keybind_namespaces_directory = if (@hasDecl(hard_root, "get_keybind_namespaces_directory")) hard_root.get_keybind_namespaces_directory else dummy.get_keybind_namespaces_directory;

    pub const ConfigDirError = if (@hasDecl(hard_root, "ConfigDirError")) hard_root.ConfigDirError else dummy.ConfigDirError;
    pub const ConfigWriteError = if (@hasDecl(hard_root, "ConfigWriteError")) hard_root.ConfigWriteError else dummy.ConfigWriteError;

    pub const free_config = if (@hasDecl(hard_root, "free_config")) hard_root.free_config else dummy.free_config;
    pub const read_config = if (@hasDecl(hard_root, "read_config")) hard_root.read_config else dummy.read_config;
    pub const config_eql = if (@hasDecl(hard_root, "config_eql")) hard_root.config_eql else dummy.config_eql;
    pub const write_config = if (@hasDecl(hard_root, "write_config")) hard_root.write_config else dummy.write_config;
    pub const exists_config = if (@hasDecl(hard_root, "exists_config")) hard_root.exists_config else dummy.exists_config;
    pub const get_config_file_name = if (@hasDecl(hard_root, "get_config_file_name")) hard_root.get_config_file_name else dummy.get_config_file_name;
    pub const get_restore_file_name = if (@hasDecl(hard_root, "get_restore_file_name")) hard_root.get_restore_file_name else dummy.get_restore_file_name;
    pub const encode_path_to_filename = if (@hasDecl(hard_root, "encode_path_to_filename")) hard_root.encode_path_to_filename else dummy.encode_path_to_filename;
    pub const get_session_file_name = if (@hasDecl(hard_root, "get_session_file_name")) hard_root.get_session_file_name else dummy.get_session_file_name;
    pub const get_restart_session_file_name = if (@hasDecl(hard_root, "get_restart_session_file_name")) hard_root.get_restart_session_file_name else dummy.get_restart_session_file_name;

    pub const read_theme = if (@hasDecl(hard_root, "read_theme")) hard_root.read_theme else dummy.read_theme;
    pub const write_theme = if (@hasDecl(hard_root, "write_theme")) hard_root.write_theme else dummy.write_theme;
    pub const list_themes = if (@hasDecl(hard_root, "list_themes")) hard_root.list_themes else dummy.list_themes;
    pub const get_theme_file_name = if (@hasDecl(hard_root, "get_theme_file_name")) hard_root.get_theme_file_name else dummy.get_theme_file_name;
    pub const get_theme_directory = if (@hasDecl(hard_root, "get_theme_directory")) hard_root.get_theme_directory else dummy.get_theme_directory;

    pub const exit = if (@hasDecl(hard_root, "exit")) hard_root.exit else dummy.exit;
    pub const print_exit_status = if (@hasDecl(hard_root, "print_exit_status")) hard_root.print_exit_status else dummy.print_exit_status;
    pub const set_restart_with_sudo = if (@hasDecl(hard_root, "set_restart_with_sudo")) hard_root.set_restart_with_sudo else dummy.set_restart_with_sudo;

    pub const is_directory = if (@hasDecl(hard_root, "is_directory")) hard_root.is_directory else dummy.is_directory;
    pub const is_file = if (@hasDecl(hard_root, "is_file")) hard_root.is_file else dummy.is_file;

    pub const shorten_path = if (@hasDecl(hard_root, "shorten_path")) hard_root.shorten_path else dummy.shorten_path;

    pub const max_diff_lines = if (@hasDecl(hard_root, "max_diff_lines")) hard_root.max_diff_lines else dummy.max_diff_lines;

    pub const FlowEnv = if (@hasDecl(hard_root, "FlowEnv")) hard_root.FlowEnv else dummy.FlowEnv;
    pub const get_flow_env = if (@hasDecl(hard_root, "get_flow_env")) hard_root.get_flow_env else dummy.get_flow_env;
    pub const get_flow_env_export_name = if (@hasDecl(hard_root, "get_flow_env_export_name")) hard_root.get_flow_env_export_name else dummy.get_flow_env_export_name;
    pub const parse_flow_env_name = if (@hasDecl(hard_root, "parse_flow_env_name")) hard_root.parse_flow_env_name else dummy.parse_flow_env_name;
};

const dummy = struct {
    pub const FlowEnv = enum { SOCKET, TERMINAL };

    pub fn get_flow_env(_: FlowEnv, _: ?*?[]const u8) ?[]const u8 {
        @panic("dummy get_flow_env call");
    }

    pub fn get_flow_env_export_name(_: FlowEnv) []const u8 {
        @panic("dummy get_flow_env_export_name call");
    }

    pub fn parse_flow_env_name(_: []const u8) ?FlowEnv {
        return null;
    }

    pub const version = "dummy-version";
    pub const version_number = "dummy-version";
    pub const version_info = "dummy-version_info";
    pub const application_name = "dummy-application_name";
    pub const application_title = "dummy-application_title";
    pub const application_subtext = "dummy-application_subtext";

    pub const max_diff_lines: usize = 250000;

    pub const ConfigDirError = error{};
    pub const ConfigWriteError = error{};

    pub fn get_init() std.process.Init {
        const static = struct {
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            var environ_map: std.process.Environ.Map = .init(std.heap.page_allocator);
        };
        return if (@import("builtin").is_test) .{
            .minimal = .{ .environ = std.testing.environ, .args = .{ .vector = &.{} } },
            .arena = &static.arena,
            .gpa = std.testing.allocator,
            .io = std.testing.io,
            .environ_map = &static.environ_map,
            .preopens = .empty,
        } else @panic("dummy get_init call");
    }

    pub fn get_io() std.Io {
        if (@import("builtin").is_test)
            return std.Io.Threaded.global_single_threaded.io();
        @panic("dummy get_io call");
    }

    pub fn get_now() std.Io.Timestamp {
        if (@import("builtin").is_test)
            return std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real);
        @panic("dummy get_now call");
    }

    pub fn get_state_dir(_: ?*?[]const u8) ![]const u8 {
        if (@import("builtin").is_test)
            return error.DummyRoot;
        @panic("dummy get_state_dir call");
    }

    pub fn get_cache_dir(_: ?*?[]const u8) ![]const u8 {
        @panic("dummy get_cache_dir call");
    }

    pub fn get_pid() i32 {
        @panic("dummy get_pid call");
    }

    pub fn local_timezone(_: std.mem.Allocator) error{DummyRoot}!noreturn {
        @panic("dummy local_timezone call");
    }

    pub fn default_screenshot_path(_: std.mem.Allocator, _: []u8) ![]const u8 {
        @panic("dummy default_screenshot_path call");
    }

    pub fn get_config_dir(_: ?*?[]const u8) ConfigDirError![]const u8 {
        @panic("dummy get_state_dir call");
    }

    pub fn write_config_to_writer(comptime T: type, _: T, _: *std.Io.Writer) std.Io.Writer.Error!void {
        @panic("dummy write_config_to_writer call");
    }
    pub fn write_config_to_writer_no_header(comptime T: type, _: T, _: *std.Io.Writer) std.Io.Writer.Error!void {
        @panic("dummy write_config_to_writer_no_header call");
    }
    pub fn write_non_default_config_to_writer(comptime T: type, _: T, _: *std.Io.Writer) std.Io.Writer.Error!void {
        @panic("dummy write_non_default_config_to_writer call");
    }
    pub fn record_loaded_file(_: []const u8) void {}
    pub fn write_loaded_files_to_writer(_: *std.Io.Writer) std.Io.Writer.Error!void {
        @panic("dummy write_loaded_files_to_writer call");
    }
    pub fn parse_text_config_file(T: type, _: std.mem.Allocator, _: *T, _: *[][]const u8, _: []const u8, _: []const u8) !void {
        @panic("dummy parse_text_config_file call");
    }
    pub fn list_keybind_namespaces(_: std.mem.Allocator) ![]const []const u8 {
        if (@import("builtin").is_test)
            return &.{};
        @panic("dummy list_keybind_namespaces call");
    }
    pub fn read_keybind_namespace(_: std.mem.Allocator, _: []const u8) ?[]const u8 {
        if (@import("builtin").is_test)
            return null;
        @panic("dummy read_keybind_namespace call");
    }
    pub fn write_keybind_namespace(_: []const u8, _: []const u8) !void {
        @panic("dummy write_keybind_namespace call");
    }
    pub fn get_keybind_namespace_file_name(_: []const u8, _: []u8) ![]const u8 {
        @panic("dummy get_keybind_namespace_file_name call");
    }
    pub fn get_keybind_namespaces_directory(_: []u8, _: ?*?[]const u8) ![]const u8 {
        @panic("dummy get_keybind_namespaces_directory call");
    }
    pub fn get_theme_directory(_: []u8, _: ?*?[]const u8) ![]const u8 {
        @panic("dummy get_theme_directory call");
    }

    pub fn free_config(_: std.mem.Allocator, _: ?*std.heap.ArenaAllocator) void {
        @panic("dummy free_config call");
    }
    pub fn read_config(T: type, _: std.mem.Allocator) struct { T, ?*std.heap.ArenaAllocator } {
        @panic("dummy read_config call");
    }
    pub fn config_eql(_: type, T: type, _: T, _: T) bool {
        @panic("dummy config_eql call");
    }
    pub fn write_config(_: anytype, _: std.mem.Allocator) (ConfigDirError || ConfigWriteError)!void {
        @panic("dummy write_config call");
    }
    pub fn exists_config(_: type) bool {
        @panic("dummy exists_config call");
    }
    pub fn get_config_file_name(_: type, _: []u8) ![]const u8 {
        @panic("dummy get_config_file_name call");
    }
    pub fn get_restore_file_name() ![]const u8 {
        @panic("dummy get_restore_file_name call");
    }
    pub fn encode_path_to_filename(_: *std.Io.Writer, _: []const u8) std.Io.Writer.Error!void {
        @panic("dummy encode_path_to_filename call");
    }
    pub fn get_session_file_name(_: std.mem.Allocator, _: []const u8) ![]const u8 {
        @panic("dummy get_session_file_name call");
    }
    pub fn get_restart_session_file_name(_: std.mem.Allocator) ![:0]const u8 {
        @panic("dummy get_restart_session_file_name call");
    }

    pub fn read_theme(_: std.mem.Allocator, _: []const u8) ?[]const u8 {
        @panic("dummy read_theme call");
    }
    pub fn write_theme(_: []const u8, _: []const u8) !void {
        @panic("dummy write_theme call");
    }
    pub fn list_themes(_: std.mem.Allocator) ![]const []const u8 {
        @panic("dummy list_themes call");
    }

    pub fn get_theme_file_name(_: []const u8, _: []u8) ![]const u8 {
        @panic("dummy get_theme_file_name call");
    }

    pub fn exit(_: u8) noreturn {
        @panic("dummy exit call");
    }
    pub fn print_exit_status(_: void, _: []const u8) void {
        @panic("dummy print_exit_status call");
    }
    pub fn set_restart_with_sudo() void {
        @panic("dummy set_restart_with_sudo call");
    }

    pub fn is_directory(path: []const u8) bool {
        return dummy_stat_check(path, .dir);
    }
    pub fn is_file(path: []const u8) bool {
        return dummy_stat_check(path, .file);
    }

    const StatKind = enum { file, dir };

    fn dummy_stat_check(path: []const u8, kind: StatKind) bool {
        if (path.len > std.fs.max_path_bytes) return false;
        if (comptime @import("builtin").os.tag != .linux) {
            if (comptime !@import("builtin").is_test) return false;
            const stat = std.Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch return false;
            return switch (kind) {
                .file => stat.kind == .file,
                .dir => stat.kind == .directory,
            };
        }
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        const linux = std.os.linux;
        var sx: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, buf[0..path.len :0], 0, .{ .TYPE = true }, &sx);
        if (linux.errno(rc) != .SUCCESS) return false;
        return switch (kind) {
            .file => linux.S.ISREG(sx.mode),
            .dir => linux.S.ISDIR(sx.mode),
        };
    }

    pub fn shorten_path(_: []u8, _: []const u8, _: *usize, _: usize) []const u8 {
        @panic("dummy shorten_path call");
    }
};
