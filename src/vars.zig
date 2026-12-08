const std = @import("std");
const get_init = @import("root").get_init;

const application_variable_prefix = "FLOW";
const application_domain_prefix = "DEV_FLOW_CONTROL";

var export_long_form_names: bool = false;

pub const Flow = enum {
    CONFIG_DIR,
    CACHE_DIR,
    STATE_DIR,
    KEYS_DIR,
    THEMES_DIR,
    SOCKET,
    TERMINAL,

    pub fn get(value: @This(), effective_var: ?*?[]const u8) ?[]const u8 {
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

    pub fn names(value: @This()) struct { long: []const u8, short: []const u8 } {
        return switch (value) {
            inline else => |tag| .{ .long = long(@tagName(tag)), .short = short(@tagName(tag)) },
        };
    }

    pub fn export_name(value: @This()) []const u8 {
        const name = value.names();
        return if (export_long_form_names) name.long else name.short;
    }

    pub fn parse(name: []const u8) ?@This() {
        const long_prefix = application_domain_prefix ++ "_";
        const short_prefix = application_variable_prefix ++ "_";
        const tag = if (std.mem.startsWith(u8, name, long_prefix))
            name[long_prefix.len..]
        else if (std.mem.startsWith(u8, name, short_prefix))
            name[short_prefix.len..]
        else
            return null;
        return std.meta.stringToEnum(@This(), tag);
    }

    fn preserved_on_restart(value: @This()) bool {
        return switch (value) {
            .CONFIG_DIR, .CACHE_DIR, .STATE_DIR, .KEYS_DIR, .THEMES_DIR => true,
            .SOCKET, .TERMINAL => false,
        };
    }

    pub fn short(comptime name: []const u8) []const u8 {
        return application_variable_prefix ++ "_" ++ name;
    }

    pub fn long(comptime name: []const u8) []const u8 {
        return application_domain_prefix ++ "_" ++ name;
    }

    pub fn init_export_long_form_names() void {
        const environ = get_init().environ_map;
        inline for (comptime std.enums.values(@This())) |value| {
            if (environ.get(value.names().long)) |_| {
                export_long_form_names = true;
                return;
            }
        }
    }
};

pub const preserved_gui = [_][]const u8{
    "HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
} ++ preserved ++ [_][]const u8{
    "WAYLAND_DISPLAY",
    "XDG_RUNTIME_DIR",
    "DISPLAY",
};

pub const preserved = blk: {
    var names: []const []const u8 = &.{};
    for (std.enums.values(Flow)) |value| if (value.preserved_on_restart()) {
        const name = value.names();
        names = names ++ &[_][]const u8{ name.long, name.short };
    };
    break :blk names[0..names.len].*;
};
