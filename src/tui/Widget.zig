const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const tp = @import("thespian");
const root = @import("soft_root").root;

const Plane = @import("renderer").Plane;
const EventHandler = @import("EventHandler");

const tui = @import("tui.zig");
pub const Box = @import("Box.zig");
pub const Pos = struct { y: i32 = 0, x: i32 = 0 };
pub const Theme = @import("theme");
pub const CustomTheme = @import("CustomTheme.zig");
pub const vscode_theme_file = @import("vscode_theme_file.zig");
const static_scopes = @import("themes").scopes;
pub const Type = @import("config").WidgetType;
pub const StyleTag = @import("config").WidgetStyle;
pub const Style = @import("WidgetStyle.zig");

ptr: *anyopaque,
plane: *Plane,
vtable: *const VTable,

const Self = @This();

pub const WalkFn = *const fn (ctx: *anyopaque, w: Self, evt: WalkEvent) bool;

pub const WalkEvent = enum {
    visit,
    begin,
    end,
};

pub const Direction = enum { horizontal, vertical };
pub const Layout = union(enum) {
    dynamic,
    static: usize,

    pub inline fn eql(self: Layout, other: Layout) bool {
        return switch (self) {
            .dynamic => switch (other) {
                .dynamic => true,
                .static => false,
            },
            .static => |s| switch (other) {
                .dynamic => false,
                .static => |o| s == o,
            },
        };
    }
};

pub var scopes: [][]const u8 = &.{};
var scope_list: std.ArrayList([]const u8) = .empty;
var scopes_mutex: std.Io.Mutex = .init;

fn lock_scopes() void {
    scopes_mutex.lockUncancelable(root.get_io());
}

fn unlock_scopes() void {
    scopes_mutex.unlock(root.get_io());
}

pub const ThemeInfo = struct {
    name: []const u8,
    storage: ?Theme = null,
    storage_hash: u64 = 0,

    fn get(self: *@This(), allocator: std.mem.Allocator) ?Theme {
        lock_scopes();
        defer unlock_scopes();
        defer scopes = scope_list.items;
        if (scope_list.capacity == 0)
            scope_list.appendSlice(allocator, &static_scopes) catch @panic("OOM get");

        if (self.load_theme_file(allocator) catch null) |parsed_theme|
            return parsed_theme;

        for (static_themes) |theme_| {
            if (std.mem.eql(u8, theme_.name, self.name))
                return theme_;
        }

        return null;
    }

    fn load_theme_file(self: *@This(), allocator: std.mem.Allocator) !?Theme {
        return self.load_theme_file_internal(allocator) catch |e| {
            std.log.err("Error loading theme '{s}' from file: {t}", .{ self.name, e });
            return e;
        };
    }
    fn load_theme_file_internal(self: *@This(), allocator: std.mem.Allocator) !?Theme {
        const json_str = root.read_theme(allocator, self.name) orelse return null;
        defer allocator.free(json_str);
        const hash = std.hash.Wyhash.hash(0, json_str);
        if (self.storage) |storage| if (self.storage_hash == hash) return storage;
        // the old theme may still be in use, so it is freed in deinit_themes
        if (self.storage != null) try retired_themes.ensureUnusedCapacity(allocator, 1);
        const custom = try std.json.parseFromSlice(CustomTheme, allocator, json_str, .{ .allocate = .alloc_always });
        defer custom.deinit();
        defer scopes = scope_list.items;
        const theme = try custom.value.toTheme(allocator, &scope_list);
        if (self.storage) |old| retired_themes.appendAssumeCapacity(old);
        self.storage = theme;
        self.storage_hash = hash;
        return theme;
    }
};

var themes_: ?std.StringHashMap(*ThemeInfo) = null;
var retired_themes: std.ArrayList(Theme) = .empty;
var theme_names_: ?[]const []const u8 = null;
var theme_users: usize = 0;
var themes_mutex: std.Io.Mutex = .init;

fn lock_themes() void {
    themes_mutex.lockUncancelable(root.get_io());
}

fn unlock_themes() void {
    themes_mutex.unlock(root.get_io());
}
const static_themes = @import("themes").themes;

fn get_themes(allocator: std.mem.Allocator) *std.StringHashMap(*ThemeInfo) {
    if (themes_) |*themes__| return themes__;

    const theme_files = root.list_themes(allocator) catch |e| ret: {
        std.log.err("failed to list themes: {t}", .{e});
        break :ret &.{};
    };
    var themes: std.StringHashMap(*ThemeInfo) = .init(allocator);
    defer allocator.free(theme_files);
    for (theme_files) |file| {
        const theme_info = allocator.create(ThemeInfo) catch @panic("OOM get_themes");
        theme_info.* = .{
            .name = file,
        };
        themes.put(theme_info.name, theme_info) catch @panic("OOM get_themes");
    }

    for (static_themes) |theme_| if (!themes.contains(theme_.name)) {
        const theme_info = allocator.create(ThemeInfo) catch @panic("OOM get_themes");
        theme_info.* = .{
            .name = if (builtin.mode == .debug) allocator.dupe(u8, theme_.name) catch @panic("OOM get_themes") else theme_.name,
        };
        themes.put(theme_info.name, theme_info) catch @panic("OOM get_themes");
    };
    themes_ = themes;
    return &themes_.?;
}

pub fn retain_themes() void {
    lock_themes();
    defer unlock_themes();
    theme_users += 1;
}

pub fn release_themes(allocator: std.mem.Allocator) void {
    lock_themes();
    defer unlock_themes();
    theme_users -= 1;
    if (theme_users == 0) deinit_themes(allocator);
}

fn deinit_themes(allocator: std.mem.Allocator) void {
    if (theme_names_) |names| allocator.free(names);
    theme_names_ = null;
    if (themes_) |*themes| {
        var it = themes.valueIterator();
        while (it.next()) |theme_info| {
            if (theme_info.*.storage) |theme| free_theme(allocator, theme);
            allocator.free(theme_info.*.name);
            allocator.destroy(theme_info.*);
        }
        themes.deinit();
    }
    themes_ = null;
    for (retired_themes.items) |theme| free_theme(allocator, theme);
    retired_themes.deinit(allocator);
    retired_themes = .empty;
    lock_scopes();
    defer unlock_scopes();
    if (scope_list.items.len > static_scopes.len)
        for (scope_list.items[static_scopes.len..]) |scope| allocator.free(scope);
    scope_list.deinit(allocator);
    scope_list = .empty;
    scopes = &.{};
}

fn free_theme(allocator: std.mem.Allocator, theme: Theme) void {
    allocator.free(theme.name);
    allocator.free(theme.description);
    allocator.free(theme.tokens);
}

fn get_theme_names() []const []const u8 {
    if (theme_names_) |names_| return names_;
    const themes = themes_ orelse return &.{};
    var i = get_themes(themes.allocator).iterator();
    var names: std.ArrayList([]const u8) = .empty;
    while (i.next()) |theme_| names.append(themes.allocator, theme_.value_ptr.*.name) catch @panic("OOM get_theme_names");
    std.mem.sort([]const u8, names.items, {}, struct {
        fn cmp(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.cmp);
    theme_names_ = names.toOwnedSlice(themes.allocator) catch @panic("OOM get_theme_names");
    return theme_names_.?;
}

pub fn get_theme_by_name(allocator: std.mem.Allocator, name_: []const u8) ?Theme {
    lock_themes();
    defer unlock_themes();
    const themes = get_themes(allocator);
    const theme = themes.get(name_) orelse return add_theme_file(allocator, name_) catch null;
    return theme.get(allocator);
}

fn add_theme_file(allocator: std.mem.Allocator, name_: []const u8) error{OutOfMemory}!?Theme {
    const theme_info = try allocator.create(ThemeInfo);
    errdefer allocator.destroy(theme_info);
    theme_info.* = .{ .name = try allocator.dupe(u8, name_) };
    errdefer allocator.free(theme_info.name);
    const theme = theme_info.get(allocator) orelse {
        allocator.free(theme_info.name);
        allocator.destroy(theme_info);
        return null;
    };
    errdefer free_theme(allocator, theme);
    const themes = get_themes(allocator);
    try themes.put(theme_info.name, theme_info);
    if (theme_names_) |names| themes.allocator.free(names);
    theme_names_ = null;
    return theme;
}

pub fn get_next_theme_by_name(name_: []const u8) []const u8 {
    lock_themes();
    defer unlock_themes();
    const theme_names = get_theme_names();
    var next = false;
    for (theme_names) |theme_name| {
        if (next)
            return theme_name;
        if (std.mem.eql(u8, theme_name, name_))
            next = true;
    }
    return theme_names[0];
}

pub fn get_prev_theme_by_name(name_: []const u8) []const u8 {
    lock_themes();
    defer unlock_themes();
    const theme_names = get_theme_names();
    const last = theme_names[theme_names.len - 1];
    var prev: ?[]const u8 = null;
    for (theme_names) |theme_name| {
        if (std.mem.eql(u8, theme_name, name_))
            return prev orelse last;
        prev = theme_name;
    }
    return last;
}

pub fn list_themes() []const []const u8 {
    lock_themes();
    defer unlock_themes();
    return get_theme_names();
}

/// add a theme file that appeared after startup
pub fn add_theme_name(allocator: std.mem.Allocator, name_: []const u8) error{OutOfMemory}!void {
    lock_themes();
    defer unlock_themes();
    const themes = get_themes(allocator);
    if (themes.contains(name_)) return;
    const theme_info = try allocator.create(ThemeInfo);
    errdefer allocator.destroy(theme_info);
    theme_info.* = .{ .name = try allocator.dupe(u8, name_) };
    errdefer allocator.free(theme_info.name);
    try themes.put(theme_info.name, theme_info);
    if (theme_names_) |names| themes.allocator.free(names);
    theme_names_ = null;
}

/// free the result with vscode_theme_file.deinit.
pub fn load_vscode_theme(allocator: std.mem.Allocator, file_path: []const u8) !Theme {
    lock_scopes();
    defer unlock_scopes();
    if (scope_list.capacity == 0) try scope_list.appendSlice(allocator, &static_scopes);
    defer scopes = scope_list.items;
    return vscode_theme_file.load(allocator, file_path, &scope_list);
}

pub const VTable = struct {
    deinit: *const fn (ctx: *anyopaque, allocator: Allocator) void,
    send: *const fn (ctx: *anyopaque, from: tp.pid_ref, m: tp.message) error{Exit}!bool,
    update: *const fn (ctx: *anyopaque) void,
    render: *const fn (ctx: *anyopaque, theme: *const Theme) bool,
    resize: *const fn (ctx: *anyopaque, pos: Box) void,
    layout: *const fn (ctx: *anyopaque) Layout,
    subscribe: *const fn (ctx: *anyopaque, h: EventHandler) error{NotSupported}!void,
    unsubscribe: *const fn (ctx: *anyopaque, h: EventHandler) error{NotSupported}!void,
    get: *const fn (ctx: *const anyopaque, name_: []const u8) ?Self,
    walk: *const fn (ctx: *anyopaque, walk_ctx: *anyopaque, f: WalkFn) bool,
    focus: *const fn (ctx: *anyopaque) void,
    unfocus: *const fn (ctx: *anyopaque) void,
    hover: *const fn (ctx: *const anyopaque) bool,
    type_name: []const u8,
};

pub fn to(pimpl: anytype) Self {
    const impl = @typeInfo(@TypeOf(pimpl));
    const child: type = impl.pointer.child;
    return .{
        .ptr = pimpl,
        .plane = &pimpl.plane,
        .vtable = comptime &.{
            .type_name = @typeName(child),
            .deinit = struct {
                pub fn deinit(ctx: *anyopaque, allocator: Allocator) void {
                    return child.deinit(@as(*child, @ptrCast(@alignCast(ctx))), allocator);
                }
            }.deinit,
            .send = if (@hasDecl(child, "receive")) struct {
                pub fn f(ctx: *anyopaque, from_: tp.pid_ref, m: tp.message) error{Exit}!bool {
                    return child.receive(@as(*child, @ptrCast(@alignCast(ctx))), from_, m);
                }
            }.f else struct {
                pub fn f(_: *anyopaque, _: tp.pid_ref, _: tp.message) error{Exit}!bool {
                    return false;
                }
            }.f,
            .update = if (@hasDecl(child, "update")) struct {
                pub fn f(ctx: *anyopaque) void {
                    return child.update(@as(*child, @ptrCast(@alignCast(ctx))));
                }
            }.f else struct {
                pub fn f(_: *anyopaque) void {}
            }.f,
            .render = if (@hasDecl(child, "render")) struct {
                pub fn f(ctx: *anyopaque, theme: *const Theme) bool {
                    return child.render(@as(*child, @ptrCast(@alignCast(ctx))), theme);
                }
            }.f else struct {
                pub fn f(_: *anyopaque, _: *const Theme) bool {
                    return false;
                }
            }.f,
            .resize = if (@hasDecl(child, "handle_resize")) struct {
                pub fn f(ctx: *anyopaque, pos: Box) void {
                    return child.handle_resize(@as(*child, @ptrCast(@alignCast(ctx))), pos);
                }
            }.f else struct {
                pub fn f(ctx: *anyopaque, pos: Box) void {
                    const self: *child = @ptrCast(@alignCast(ctx));
                    self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
                    self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
                }
            }.f,
            .layout = if (@hasDecl(child, "layout")) struct {
                pub fn f(ctx: *anyopaque) Layout {
                    return child.layout(@as(*child, @ptrCast(@alignCast(ctx))));
                }
            }.f else struct {
                pub fn f(_: *anyopaque) Layout {
                    return .dynamic;
                }
            }.f,
            .subscribe = struct {
                pub fn subscribe(ctx: *anyopaque, h: EventHandler) error{NotSupported}!void {
                    return if (comptime @hasDecl(child, "subscribe"))
                        child.subscribe(@as(*child, @ptrCast(@alignCast(ctx))), h)
                    else
                        error.NotSupported;
                }
            }.subscribe,
            .unsubscribe = struct {
                pub fn unsubscribe(ctx: *anyopaque, h: EventHandler) error{NotSupported}!void {
                    return if (comptime @hasDecl(child, "unsubscribe"))
                        child.unsubscribe(@as(*child, @ptrCast(@alignCast(ctx))), h)
                    else
                        error.NotSupported;
                }
            }.unsubscribe,
            .get = struct {
                pub fn get(ctx: *const anyopaque, name_: []const u8) ?Self {
                    return if (comptime @hasDecl(child, "get")) child.get(@as(*const child, @ptrCast(@alignCast(ctx))), name_) else null;
                }
            }.get,
            .walk = struct {
                pub fn walk(ctx: *anyopaque, walk_ctx: *anyopaque, f: WalkFn) bool {
                    return if (comptime @hasDecl(child, "walk"))
                        child.walk(@as(*child, @ptrCast(@alignCast(ctx))), walk_ctx, f)
                    else
                        f(walk_ctx, to(@as(*child, @ptrCast(@alignCast(ctx)))), .visit);
                }
            }.walk,
            .focus = struct {
                pub fn focus(ctx: *anyopaque) void {
                    if (comptime @hasDecl(child, "focus")) @as(*child, @ptrCast(@alignCast(ctx))).focus();
                }
            }.focus,
            .unfocus = struct {
                pub fn unfocus(ctx: *anyopaque) void {
                    if (comptime @hasDecl(child, "unfocus")) @as(*child, @ptrCast(@alignCast(ctx))).unfocus();
                }
            }.unfocus,
            .hover = struct {
                pub fn hover(ctx: *const anyopaque) bool {
                    return if (comptime @hasField(child, "hover")) @as(*const child, @ptrCast(@alignCast(ctx))).hover else false;
                }
            }.hover,
        },
    };
}

pub fn dynamic_cast(self: Self, comptime T: type) ?*T {
    return if (std.mem.eql(u8, self.vtable.type_name, @typeName(T)))
        @as(*T, @ptrCast(@alignCast(self.ptr)))
    else
        null;
}

pub fn need_render() void {
    tui.need_render(@src());
}

pub fn need_reflow() void {
    tp.self_pid().send(.{"reflow"}) catch {};
}

pub fn name(self: Self, buf: []u8) []const u8 {
    return self.plane.name(buf);
}

pub fn box(self: Self) Box {
    return Box.from(self.plane.*);
}

pub fn deinit(self: Self, allocator: Allocator) void {
    return self.vtable.deinit(self.ptr, allocator);
}

pub fn msg(self: *const Self, m: anytype) error{Exit}!bool {
    var buf: [tp.max_message_size]u8 = undefined;
    return self.vtable.send(self.ptr, tp.self_pid(), tp.message.fmtbuf(&buf, m) catch |e| std.debug.panic("Widget.msg: {any}", .{e}));
}

pub fn send(self: *const Self, from_: tp.pid_ref, m: tp.message) error{Exit}!bool {
    return self.vtable.send(self.ptr, from_, m);
}

pub fn update(self: Self) void {
    return self.vtable.update(self.ptr);
}

pub fn render(self: Self, theme: *const Theme) bool {
    const more = self.vtable.render(self.ptr, theme);
    if (more)
        tp.trace(tp.channel.widget, .{ "continue_by", self.vtable.type_name });
    return more;
}

pub fn resize(self: Self, pos: Box) void {
    return self.vtable.resize(self.ptr, pos);
}

pub fn layout(self: Self) Layout {
    return self.vtable.layout(self.ptr);
}

pub fn subscribe(self: Self, h: EventHandler) !void {
    return self.vtable.subscribe(self.ptr, h);
}

pub fn unsubscribe(self: Self, h: EventHandler) !void {
    return self.vtable.unsubscribe(self.ptr, h);
}

pub fn get(self: *const Self, name_: []const u8) ?Self {
    var buf: [256]u8 = undefined;
    return if (std.mem.eql(u8, self.plane.name(&buf), name_))
        self.*
    else
        self.vtable.get(self.ptr, name_);
}

pub fn walk(self: *const Self, walk_ctx: *anyopaque, f: WalkFn) bool {
    return self.vtable.walk(self.ptr, walk_ctx, f);
}

pub fn focus(self: *const Self) void {
    self.vtable.focus(self.ptr);
}

pub fn unfocus(self: *const Self) void {
    self.vtable.unfocus(self.ptr);
}

pub fn hover(self: *const Self) bool {
    return self.vtable.hover(self.ptr);
}

pub fn is_coord_inside(self: *const Self, coord: @import("MouseEvent").Coord) bool {
    if (self.plane.layer) |layer| if (layer.clip) |clip|
        if (!clip.contains(coord.x, coord.y)) return false;
    return self.plane.pixel_frame().contains(coord.x, coord.y);
}

pub fn z_rank(self: *const Self) i32 {
    return if (self.plane.layer) |l| @backingInt(l.z_index) else std.math.minInt(i32);
}

pub fn empty(allocator: Allocator, parent: Plane, layout_: Layout) !Self {
    const child: type = struct { plane: Plane, layout: Layout };
    const widget = try allocator.create(child);
    errdefer allocator.destroy(widget);
    const n = try Plane.init(&(Box{}).opts("empty"), parent);
    widget.* = .{ .plane = n, .layout = layout_ };
    return .{
        .ptr = widget,
        .plane = &widget.plane,
        .vtable = comptime &.{
            .type_name = @typeName(child),
            .deinit = struct {
                pub fn deinit(ctx: *anyopaque, allocator_: Allocator) void {
                    const self: *child = @ptrCast(@alignCast(ctx));
                    self.plane.deinit();
                    allocator_.destroy(self);
                }
            }.deinit,
            .send = struct {
                pub fn receive(_: *anyopaque, _: tp.pid_ref, _: tp.message) error{Exit}!bool {
                    return false;
                }
            }.receive,
            .update = struct {
                pub fn update(_: *anyopaque) void {}
            }.update,
            .render = struct {
                pub fn render(_: *anyopaque, _: *const Theme) bool {
                    return false;
                }
            }.render,
            .resize = struct {
                pub fn resize(ctx: *anyopaque, pos: Box) void {
                    const self: *child = @ptrCast(@alignCast(ctx));
                    self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
                    self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
                }
            }.resize,
            .layout = struct {
                pub fn layout(ctx: *anyopaque) Layout {
                    const self: *child = @ptrCast(@alignCast(ctx));
                    return self.layout;
                }
            }.layout,
            .subscribe = struct {
                pub fn subscribe(_: *anyopaque, _: EventHandler) error{NotSupported}!void {
                    return error.NotSupported;
                }
            }.subscribe,
            .unsubscribe = struct {
                pub fn unsubscribe(_: *anyopaque, _: EventHandler) error{NotSupported}!void {
                    return error.NotSupported;
                }
            }.unsubscribe,
            .get = struct {
                pub fn get(_: *const anyopaque, _: []const u8) ?Self {
                    return null;
                }
            }.get,
            .walk = struct {
                pub fn walk(_: *anyopaque, _: *anyopaque, _: WalkFn) bool {
                    return false;
                }
            }.walk,
            .focus = struct {
                pub fn focus(_: *anyopaque) void {}
            }.focus,
            .unfocus = struct {
                pub fn unfocus(_: *anyopaque) void {}
            }.unfocus,
            .hover = struct {
                pub fn hover(_: *const anyopaque) bool {
                    return false;
                }
            }.hover,
        },
    };
}
