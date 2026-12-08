/// Expand variables in arg
/// {{project}} - The path to the current project directory
/// {{project_name}} - The basename of the current project directory
/// {{file}} - The path to the current file
/// {{line}} - The line number of the primary cursor
/// {{column}} - The column of the primary cursor
/// {{selection}} - The current selection of the primary cursor
/// {{selections}} - All current selections seperated by NL characters
/// {{selectionsZ}} - All current selections separated by NULL characters
/// {{selections*}} - All current selections expanded to multiple quoted arguments
/// {{indent_mode}} - The current indent mode ("tabs" or "spaces")
/// {{indent_size}} - The current indent size (in columns)
/// {{reflow_width}} - The current reflow width (in columns)
/// {{blame_commit}} - The blame commit ID at the line number of the primary cursor
/// {{env:VAR}} - The value of the environment variable VAR (left unexpanded if unset)
/// {{shell}} - The default interactive shell (pwsh/powershell/%COMSPEC% on Windows, $SHELL otherwise)
/// {{url}} - The url being opened (url_handler only)
pub fn expand(allocator: Allocator, arg: []const u8) Error![]const u8 {
    return expand_vars(allocator, arg, &.{});
}

/// Expand variables in arg, with additional caller supplied variables that
/// take precedence over the builtin ones
pub fn expand_vars(allocator: Allocator, arg: []const u8, vars: []const Var) Error![]const u8 {
    var result: std.Io.Writer.Allocating = .init(allocator);
    defer result.deinit();
    var iter = arg;

    while (iter.len > 0) {
        const pos_begin = std.mem.indexOf(u8, iter, var_begin_mark) orelse {
            try result.writer.writeAll(iter);
            break;
        };
        try result.writer.writeAll(iter[0..pos_begin]);
        iter = iter[pos_begin + var_begin_mark.len ..];

        const pos_end = std.mem.indexOf(u8, iter, var_end_mark) orelse {
            try result.writer.writeAll(iter);
            break;
        };
        const var_name = iter[0..pos_end];
        iter = iter[pos_end + var_end_mark.len ..];

        if (find_var(vars, var_name)) |value| {
            try result.writer.writeAll(value);
            continue;
        }

        if (std.mem.startsWith(u8, var_name, env_prefix)) {
            if (get_child_env_var(var_name[env_prefix.len..])) |value|
                try result.writer.writeAll(value)
            else {
                std.log.info("expansion of variable '{s}' failed: env var not found", .{var_name});
                try result.writer.print("{s}{s}{s}", .{ var_begin_mark, var_name, var_end_mark });
            }
            continue;
        }

        const func = variables.get(var_name) orelse {
            std.log.err("unknown variable '{s}'", .{var_name});
            return error.NotFound;
        };
        const text = func(allocator) catch |e| {
            std.log.err("expansion of variable '{s}' failed: {t}", .{ var_name, e });
            try result.writer.writeAll(arg);
            return e;
        };
        defer allocator.free(text);
        try result.writer.writeAll(text);
    }
    return try result.toOwnedSlice();
}

fn get_child_env_var(name: []const u8) ?[]const u8 {
    const flow_env = root.parse_flow_env_name(name) orelse return root.get_init().environ_map.get(name);
    if (flow_env == .SOCKET) {
        const rc_socket = tp.env.get().str("rc-socket");
        if (rc_socket.len > 0) return rc_socket;
    }
    return root.get_flow_env(flow_env, null);
}

fn find_var(vars: []const Var, name: []const u8) ?[]const u8 {
    for (vars) |v| if (std.mem.eql(u8, v.name, name)) return v.value;
    return null;
}

pub fn expand_cbor(allocator: Allocator, args_cbor: cbor.Raw) !cbor.Raw {
    var result: std.Io.Writer.Allocating = .init(allocator);
    defer result.deinit();
    var iter = args_cbor.bytes;
    var len = try cbor.decodeArrayHeader(&iter);
    try cbor.writeArrayHeader(&result.writer, len);
    while (len > 0) : (len -= 1) {
        var arg: []const u8 = undefined;
        if (try cbor.matchValue(&iter, cbor.extract(&arg))) {
            const expanded = try expand(allocator, arg);
            defer allocator.free(expanded);
            try cbor.writeValue(&result.writer, expanded);
        } else {
            if (try cbor.matchValue(&iter, cbor.extract_cbor(&arg)))
                try result.writer.writeAll(arg);
        }
    }
    return .{ .bytes = try result.toOwnedSlice() };
}

pub const Var = struct { name: []const u8, value: []const u8 };

const var_begin_mark = "{{";
const var_end_mark = "}}";
const env_prefix = "env:";

pub const Error = error{
    OutOfMemory,
    WriteFailed,
    NotFound,
    Unavailable,
};
const variables = std.StaticStringMap(Function).initComptime(get_functions());

const functions = struct {
    pub fn project(allocator: Allocator) Error![]const u8 {
        return try allocator.dupe(u8, tp.env.get().str("project"));
    }

    pub fn project_name(allocator: Allocator) Error![]const u8 {
        const project_ = tp.env.get().str("project");
        const basename_begin = std.mem.lastIndexOfScalar(u8, project_, std.fs.path.sep);
        const basename = if (basename_begin) |begin| project_[begin + 1 ..] else project_;
        return try allocator.dupe(u8, basename);
    }

    pub fn file(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        return allocator.dupe(u8, ed.file_path orelse return error.Unavailable);
    }

    pub fn line(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{d}", .{ed.get_primary().cursor.row + 1});
        return stream.toOwnedSlice();
    }

    pub fn column(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{d}", .{ed.get_primary().cursor.col + 1});
        return stream.toOwnedSlice();
    }

    pub fn selection(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        const sel = ed.get_primary().selection orelse return error.Unavailable;
        return allocator.dupe(u8, ed.get_selection(sel, allocator) catch return error.Unavailable);
    }

    pub fn selections(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var results: std.Io.Writer.Allocating = .init(allocator);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = cursel.selection orelse continue;
            const text = ed.get_selection(sel, allocator) catch return error.WriteFailed;
            defer allocator.free(text);
            try results.writer.writeAll(text);
            try results.writer.writeByte('\n');
        };
        return try results.toOwnedSlice();
    }

    pub fn selectionsZ(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var results: std.Io.Writer.Allocating = .init(allocator);
        for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = cursel.selection orelse continue;
            const text = ed.get_selection(sel, allocator) catch return error.WriteFailed;
            defer allocator.free(text);
            try results.writer.writeAll(text);
            try results.writer.writeByte(0);
        };
        return try results.toOwnedSlice();
    }

    // pub fn @"selections*"(allocator: Allocator) Error![][]const u8 {
    //     const mv = tui.mainview() orelse return error.Unavailable;
    //     const ed = mv.get_active_editor() orelse return error.Unavailable;
    //     var results: std.ArrayList([]const u8) = .empty;
    //     for (ed.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
    //         const sel = cursel.selection orelse continue;
    //         (try results.addOne(allocator)).* = ed.get_selection(sel, allocator);
    //     };
    //     return results.toOwnedSlice(allocator);
    // }

    /// {{indent_mode}} - The current indent mode ("tabs" or "spaces")
    pub fn indent_mode(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{t}", .{ed.indent_mode});
        return stream.toOwnedSlice();
    }

    /// {{indent_size}} - The current indent size (in columns)
    pub fn indent_size(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{d}", .{ed.indent_size});
        return stream.toOwnedSlice();
    }

    /// {{reflow_width}} - The current reflow width (in columns)
    pub fn reflow_width(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{d}", .{ed.reflow_width orelse tui.config().reflow_width});
        return stream.toOwnedSlice();
    }

    /// {{blame_commit}} - The blame commit ID at the line number of the primary cursor
    pub fn blame_commit(allocator: Allocator) Error![]const u8 {
        const mv = tui.mainview() orelse return error.Unavailable;
        const ed = mv.get_active_editor() orelse return error.Unavailable;
        const row = ed.get_primary().cursor.row;
        const commit = ed.get_vcs_blame(row);
        const id = if (commit) |c| c.id else return error.Unavailable;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        try stream.writer.print("{s}", .{id});
        return stream.toOwnedSlice();
    }

    /// {{shell}} - The default interactive shell: on Windows the first of
    /// pwsh.exe / powershell.exe found in PATH, else %COMSPEC%; otherwise $SHELL.
    /// The Windows result is quoted so a path with spaces survives command line
    /// splitting; the whole value is re-split before spawning.
    pub fn shell(allocator: Allocator) Error![]const u8 {
        if (builtin.os.tag == .windows) {
            // find_binary_in_path appends PATHEXT, so search without the extension.
            for ([_][]const u8{ "pwsh", "powershell" }) |candidate|
                if (bin_path.find_binary_in_path(allocator, candidate) catch null) |found| {
                    defer allocator.free(found);
                    return std.fmt.allocPrint(allocator, "\"{s}\"", .{found});
                };
            const comspec = root.get_init().environ_map.get("COMSPEC") orelse "cmd.exe";
            return std.fmt.allocPrint(allocator, "\"{s}\"", .{comspec});
        }
        return allocator.dupe(u8, root.get_init().environ_map.get("SHELL") orelse "/bin/sh");
    }
};

fn get_functions() []struct { []const u8, Function } {
    comptime switch (@typeInfo(functions)) {
        .@"struct" => |info| {
            var funcs: [info.decl_names.len]FunctionDef = undefined;
            for (info.decl_names, 0..) |name, i|
                funcs[i] = .{ name, &@field(functions, name) };
            return &funcs;
        },
        else => @compileError("expected tuple or struct type"),
    };
}

const Function = *const fn (allocator: Allocator) Error![]const u8;
const FunctionDef = struct { []const u8, Function };

const std = @import("std");
const builtin = @import("builtin");
const Allocator = @import("std").mem.Allocator;
const tp = @import("thespian");
const cbor = @import("cbor");
const tui = @import("tui.zig");
const bin_path = @import("bin_path");
const root = @import("soft_root").root;
