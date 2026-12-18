const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const tracy = @import("tracy");
const ripgrep = @import("ripgrep");
const root = @import("soft_root").root;
const crash = @import("crash");
const location_history = @import("location_history");
const project_manager = @import("project_manager");
const file_link = @import("file_link");
const log = @import("log");
const shell = @import("shell");
const syntax = @import("syntax");
const richdoc = @import("richdoc");
const file_type_config = @import("file_type_config");
const lsp_config = @import("lsp_config");
const builtin = @import("builtin");
const conpty_downloader = @import("conpty_download.zig");
const build_options = @import("build_options");

const Plane = @import("renderer").Plane;
const Layer = @import("renderer").Layer;
const input = @import("input");
const MouseEvent = @import("MouseEvent");
const command = @import("command");
const Buffer = @import("Buffer");
const VcsStatus = @import("VcsStatus");
const BufferManager = Buffer.Manager;
const FileStore = @import("FileStore");
const EditSet = @import("EditSet");
const keybind = @import("keybind");

const tui = @import("tui.zig");
const Box = @import("Box.zig");
const EventHandler = @import("EventHandler");
const Widget = @import("Widget.zig");
const WidgetList = @import("WidgetList.zig");
const WidgetStack = @import("WidgetStack.zig");
const ed = @import("editor.zig");
const CompletionProviders = @import("CompletionProviders.zig");
const buffer_lsp = @import("buffer_lsp.zig");
const home = @import("home.zig");
const LspInfo = @import("lsp_info.zig");

const logview = @import("logview.zig");
const filelist_view = @import("filelist_view.zig");
const FileList = @import("FileList.zig");
const OverlayLine = @import("OverlayLine.zig");
const Minilog = @import("status/minilog.zig");
const Filestate = @import("status/filestate.zig");
const Modestate = @import("status/modestate.zig");
const MiniModeOverlay = @import("MiniModeOverlay.zig");
const info_view = @import("info_view.zig");
const info_history = @import("info_history.zig");
const input_view = @import("inputview.zig");
const keybind_view = @import("keybindview.zig");
const terminal_view = @import("terminal_view.zig");
const project_view_state = @import("project_view_state.zig");
const PanelArea = @import("PanelArea.zig");
const panel_registry = @import("panel_registry.zig");
const Panel = @import("Panel.zig");
const Vt = @import("Vt.zig");
const MenuBar = @import("MenuBar.zig");

const Self = @This();
const Commands = command.Collection(cmds);

allocator: std.mem.Allocator,
plane: Plane,
widgets: *WidgetList,
widgets_widget: Widget,
floating_views: WidgetStack,
commands: Commands = undefined,
menu_bar: ?*MenuBar = null,
menu_bar_layer: ?Widget = null,
bars_hidden: bool = false,
top_bar: ?Widget = null,
top_bar_hidden: bool = false,
bottom_bar: ?Widget = null,
bottom_bar_hidden: bool = false,
bottom_bar_drag: ?struct { bottom: i32, offset: i32 } = null,
views: *WidgetList,
views_widget: Widget,
active_view: usize = 0,
view_layer_ids: std.ArrayList(ed.LayerIds) = .empty,
project_view_states: project_view_state,
panes: *WidgetList,
panes_widget: Widget,
bottom_area: *PanelArea = undefined,
panel_layout_state: ?[]const u8 = null,
link_line: ?struct { text: []const u8, area: Box } = null,
link_line_overlay: OverlayLine = .{ .name = "link_line.layer" },
mini_mode_overlay: MiniModeOverlay = .{},
vcs_commits: std.StringHashMapUnmanaged([]const u8) = .empty,
last_match_text: ?[]const u8 = null,
location_history_: location_history,
info_history_: info_history,
buffer_manager: Buffer.Manager,
completion_providers: CompletionProviders = .{},
filelist_streams: std.array_hash_map.Auto(FileList.Stream, StreamInfo) = .empty,
next_filelist_stream: FileList.Stream = FileList.stream_first_dynamic,
filelists: FileList.Manager = undefined,
file_operations: std.AutoHashMapUnmanaged(usize, FileOperationRequest) = .empty,
symbols: std.ArrayList(u8) = .empty,
editor_followers: std.ArrayList(command.Reply) = .empty,
symbols_complete: bool = true,
closing_project: bool = false,
lsp_info: LspInfo,
quit_on_terminal_exit: bool = false,
quit_on_document_close: bool = false,
navigate_render_block: ?tui.RenderBlock = null,
pending_navigations: usize = 0,
after_navigations: std.ArrayList([]const u8) = .empty,
startup_render_block: ?tui.RenderBlock = null,
quit_render_block: ?tui.RenderBlock = null,

pub const CreateError = error{ OutOfMemory, ThespianSpawnFailed };

pub fn create(allocator: std.mem.Allocator) CreateError!Widget {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .plane = tui.plane(),
        .top_bar_hidden = !tui.config().top_bar_enabled,
        .bottom_bar_hidden = !tui.config().bottom_bar_enabled,
        .widgets = undefined,
        .widgets_widget = undefined,
        .floating_views = WidgetStack.init(allocator),
        .location_history_ = try location_history.create(),
        .info_history_ = .init(allocator),
        .views = undefined,
        .views_widget = undefined,
        .panes = undefined,
        .panes_widget = undefined,
        .buffer_manager = Buffer.Manager.init(allocator, tui.config().retain_symlinks),
        .lsp_info = .init(allocator),
        .filelists = FileList.Manager.init(allocator),
        .project_view_states = .init(allocator),
    };
    self.set_edit_set_applier();
    self.set_shown_hook();
    self.set_save_all_hook();
    project_manager.request_file_store() catch |e| std.log.err("request_file_store: {}", .{e});
    if (tui.config().enable_editorconfig)
        project_manager.editorconfig_client(.add) catch |e| std.log.err("editorconfig_client: {}", .{e});
    self.startup_render_block = tui.block_render(startup_render_block_timeout_ms, "startup");
    errdefer self.unblock_startup_render();
    try self.commands.init(self);
    const w = Widget.to(self);

    const widgets = try WidgetList.createV(allocator, self.plane, @typeName(Self) ++ ".widgets", .dynamic);
    widgets.trailing_z_index = .panel;
    self.widgets = widgets;
    self.widgets_widget = widgets.widget();

    {
        const bar_layer = try tui.WidgetLayerBox.create(allocator, widgets.plane, .{ .name = "menu_bar.layer" });
        bar_layer.z_index = .topbar;
        const bar = try MenuBar.create(allocator, bar_layer.inner_plane(), &@import("menu/Main.zig").menu);
        bar.layer = bar_layer;
        bar_layer.set(bar.widget());
        self.menu_bar = bar;
        self.menu_bar_layer = (try widgets.addP(bar_layer.widget())).*;
        self.update_menu_bar_visibility();
    }

    if (tui.config().top_bar.len > 0) {
        const bar_layer = try tui.WidgetLayerBox.create(allocator, widgets.plane, .{ .name = "top_bar.layer" });
        bar_layer.z_index = .topbar;
        const bar = try @import("status/bar.zig").create(allocator, bar_layer.inner_plane(), tui.config().top_bar, .none, null);
        bar_layer.set(bar);
        self.top_bar = (try widgets.addP(bar_layer.widget())).*;
    }

    const views = try WidgetList.createH(allocator, widgets.plane, @typeName(Self) ++ ".views", .dynamic);
    self.views = views;
    self.views_widget = views.widget();
    try views.add(try Widget.empty(allocator, self.views_widget.plane.*, .dynamic));

    const panes = try WidgetList.createH(allocator, widgets.plane, @typeName(Self) ++ ".panes", .dynamic);
    self.panes = panes;
    self.panes_widget = panes.widget();
    try self.update_panes_layout();

    try widgets.add(self.panes_widget);

    if (tui.config().bottom_bar.len > 0) {
        const bar_style: @import("status/bar.zig").Style = if (tui.config().show_bottom_bar_grip) .grip else .none;
        const bar_layer = try tui.WidgetLayerBox.create(allocator, widgets.plane, .{
            .name = "bottom_bar.layer",
            .placement = .bottom_left,
        });
        bar_layer.z_index = .statusbar;
        bar_layer.shadow = .{
            .edges = .{ .top = true, .right = false, .bottom = false, .left = false },
            .bleed = .{ .top = false, .right = true, .bottom = true, .left = true },
        };
        const bar = try @import("status/bar.zig").create(allocator, bar_layer.inner_plane(), tui.config().bottom_bar, bar_style, EventHandler.bind(self, handle_bottom_bar_event));
        bar_layer.set(bar);
        self.bottom_bar = (try widgets.addP(bar_layer.widget())).*;
    }
    self.update_bars_visibility();
    self.bottom_area = try PanelArea.create(allocator, widgets, .bottom);
    self.bottom_area.on_maximize = .{ .ctx = self, .f = panel_maximized };
    if (tp.env.get().is("show-input")) {
        self.toggle_inputview_async();
        self.toggle_keybindview_async();
        tp.self_pid().send(.{ "cmd", "panel_split" }) catch {};
    }
    if (tp.env.get().is("show-log"))
        self.toggle_logview_async();
    return w;
}

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    self.completion_providers.deinit(self.allocator);
    self.bottom_area.deinit();
    self.hide_link_line();
    self.link_line_overlay.deinit(allocator);
    self.mini_mode_overlay.deinit(allocator);
    if (self.panel_layout_state) |state| allocator.free(state);
    for (self.after_navigations.items) |m| self.allocator.free(m);
    self.after_navigations.deinit(self.allocator);
    var vcs_commits = self.vcs_commits.iterator();
    while (vcs_commits.next()) |p| {
        allocator.free(p.key_ptr.*);
        allocator.free(p.value_ptr.*);
    }
    self.vcs_commits.deinit(allocator);
    self.location_history_.deinit();
    self.info_history_.deinit();
    terminal_view.shutdown_all();
    self.commands.deinit();
    self.widgets.deinit(allocator);
    self.symbols.deinit(allocator);
    self.editor_followers.deinit(allocator);
    self.floating_views.deinit();
    self.view_layer_ids.deinit(allocator);
    self.buffer_manager.deinit();
    self.lsp_info.deinit();
    self.filelists.deinit();
    var file_operations = self.file_operations.valueIterator();
    while (file_operations.next()) |request| request.deinit(allocator);
    self.file_operations.deinit(allocator);
    self.filelist_streams.deinit(self.allocator);
    self.project_view_states.deinit();
    self.store_last_match_text(null);
    allocator.destroy(self);
}

// Receives the file_path to identify symbols to clear
pub fn clear_symbols(self: *Self, _: []const u8) void {
    self.symbols.clearRetainingCapacity();
}

pub fn receive(self: *Self, from_: tp.pid_ref, m: tp.message) error{Exit}!bool {
    var path: []const u8 = undefined;
    var begin_line: usize = undefined;
    var begin_pos: usize = undefined;
    var end_line: usize = undefined;
    var end_pos: usize = undefined;
    var lines: []const u8 = undefined;
    var content_kind: []const u8 = undefined;
    var goto_args: []const u8 = undefined;
    var line: ?i64 = null;
    var column: ?i64 = null;
    var offset: ?i64 = null;
    var listener_track: BufferManager.Track = undefined;
    var listener_piid: tp.piid = undefined;
    var listener_id: u64 = undefined;
    var stream: FileList.Stream = undefined;

    if (try m.match(.{ "FLS", tp.extract(&stream), "done" })) {
        self.close_filelist_stream(stream);
        return true;
    } else if (try m.match(.{ "FLS", tp.extract(&stream), tp.extract(&path), tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos), tp.extract(&lines) })) {
        if (self.filelist_stream_list(stream)) |list_id|
            try self.add_filelist_entry(list_id, path, begin_line, begin_pos, end_line, end_pos, lines, .Information, .foreground);
        return true;
    } else if (try m.match(.{ "HREF", tp.extract(&path), tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos) })) {
        if (self.get_editor_for_file(path)) |editor| editor.add_highlight_reference(.{
            .begin = .{ .row = begin_line, .col = begin_pos },
            .end = .{ .row = end_line, .col = end_pos },
        });
        return true;
    } else if (try m.match(.{ "HREF", tp.extract(&path), "done" })) {
        if (self.get_editor_for_file(path)) |editor| editor.done_highlight_reference();
        return true;
    } else if (try m.match(.{ "hover", tp.extract(&path), tp.extract(&content_kind), tp.extract(&lines), tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos) })) {
        const kind: info_view.Kind = .from_lsp(content_kind);
        switch (tui.config().hover_info_mode) {
            .panel => if (self.get_editor_for_file(path)) |editor|
                editor.set_hover_panel_content(kind, lines) catch |e| return tp.exit_error(e, @errorReturnTrace())
            else
                self.set_info_content(kind, lines, .replace) catch {},
            .box => if (self.get_editor_for_file(path)) |editor|
                editor.set_hover_content(.{
                    .begin = .{ .row = begin_line, .col = begin_pos },
                    .end = .{ .row = end_line, .col = end_pos },
                }, kind, lines) catch |e| return tp.exit_error(e, @errorReturnTrace()),
        }
        return true;
    } else if (try m.match(.{ "navigate_complete", tp.extract(&path), tp.extract(&goto_args), tp.extract(&line), tp.extract(&column), tp.extract(&offset) })) {
        defer self.navigation_done();
        cmds.navigate_complete(self, null, path, goto_args, line, column, offset, null, .deferred, root.get_now()) catch |e| return tp.exit_error(e, @errorReturnTrace());
        return true;
    } else if (try m.match(.{ "navigate_complete", tp.extract(&path), tp.extract(&goto_args), tp.extract(&line), tp.extract(&column), tp.extract(&offset), tp.extract(&listener_track), tp.extract(&listener_piid), tp.extract(&listener_id) })) {
        defer self.navigation_done();
        const listener: BufferManager.Listener = .{ .id = listener_id, .track = listener_track, .target = .{ .process = listener_piid } };
        cmds.navigate_complete(self, null, path, goto_args, line, column, offset, listener, .deferred, root.get_now()) catch |e| {
            _ = listener.send(.{ "error", cbor.Raw{ .bytes = tp.exit_message(e, null).buf } });
            return tp.exit_error(e, @errorReturnTrace());
        };
        return true;
    } else if (try m.match(.{"navigate_failed"})) {
        defer self.navigation_done();
        self.unblock_navigate_render();
        return true;
    } else if (try m.match(.{ "navigate_failed", tp.extract(&path), tp.extract(&listener_track), tp.extract(&listener_piid), tp.extract(&listener_id) })) {
        defer self.navigation_done();
        const listener: BufferManager.Listener = .{ .id = listener_id, .track = listener_track, .target = .{ .process = listener_piid } };
        self.unblock_navigate_render();
        var reason_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buf, "open {s} failed", .{path}) catch "open failed";
        _ = listener.send(.{ "error", .{ "exit", reason } });
        return true;
    } else if (try m.match(.{ "vt", "gone" })) {
        if (self.quit_on_terminal_exit) _ = self.quit_if_idle();
        return true;
    } else if (try m.match(.{"focus_out"})) {
        self.process_focus_out() catch |e| return tp.exit_error(e, @errorReturnTrace());
    }
    return if (try self.floating_views.send(from_, m)) true else self.widgets.send(from_, m);
}

fn process_focus_out(self: *Self) error{OutOfMemory}!void {
    const buffers = try self.buffer_manager.list_unordered(self.allocator);
    defer self.allocator.free(buffers);
    for (buffers) |b| ed.auto_save_buffer(b, .on_focus_change);
}

const quit_render_block_timeout_ms = 500;

fn block_quit_render(self: *Self) void {
    if (self.quit_render_block == null)
        self.quit_render_block = tui.block_render(quit_render_block_timeout_ms, "quit");
}

fn terminal_close_will_quit(self: *const Self, closing: *const Vt) bool {
    if (!self.quit_on_terminal_exit) return false;
    if (self.buffer_manager.has_any_non_hidden_buffers()) return false;
    for (Vt.Manager.all()) |vt| if (vt != closing) return false;
    return true;
}

fn quit_if_idle(self: *Self) bool {
    if (self.buffer_manager.has_any_non_hidden_buffers()) return false;
    if (Vt.Manager.any_terminals()) return false;
    self.block_quit_render();
    tui.post_on_ui_ready(.{ "cmd", "quit_confirmed" });
    return true;
}

pub fn update(self: *Self) void {
    self.widgets.update();
    self.floating_views.update();
}

pub fn is_view_centered(self: *const Self) bool {
    const conf = tui.config();
    const centered_view_width = conf.centered_view_width;
    const screen_width = tui.screen().w;
    const need_padding = screen_width > centered_view_width;
    const have_vsplits = self.views.widgets.items.len > 1;
    const have_min_screen_width = screen_width > conf.centered_view_min_screen_width;
    const centered_view = need_padding and conf.centered_view and !have_vsplits and have_min_screen_width;
    return centered_view;
}

pub fn update_panes_layout(self: *Self) !void {
    while (self.panes.pop()) |widget| if (widget.dynamic_cast(WidgetList) == null)
        widget.deinit(self.allocator);
    if (self.is_view_centered()) {
        const conf = tui.config();
        const centered_view_width = conf.centered_view_width;
        const screen_width = tui.screen().w;
        const padding = (screen_width - centered_view_width) / 2;
        try self.panes.add(try self.create_padding_pane(padding, .pane_left));
        try self.panes.add(self.views_widget);
        try self.panes.add(try self.create_padding_pane(padding, .pane_right));
    } else {
        try self.panes.add(self.views_widget);
    }
}

fn create_padding_pane(self: *Self, padding: usize, widget_type: Widget.Type) !Widget {
    const pane = try WidgetList.createHStyled(
        self.allocator,
        self.panes_widget.plane.*,
        @typeName(Self) ++ ".pane_padding",
        .{ .static = padding },
        widget_type,
    );
    try pane.add(try Widget.empty(self.allocator, self.views_widget.plane.*, .dynamic));
    return pane.widget();
}

pub fn render(self: *Self, theme: *const Widget.Theme) bool {
    if (tui.mini_mode() == null) self.mini_mode_overlay.release_cursor();
    const views_more = self.floating_views.render(theme);
    self.widgets.trailing_background = if (theme.panel.bg) |bg| bg.color else null;
    const widgets_more = self.widgets.render(theme);
    if (self.link_line) |line|
        self.link_line_overlay.render(self.allocator, theme, line.area, .right, line.text, theme.statusbar) catch {};
    self.filelists.send_changed();
    if (self.find_in_hidden_bar(Minilog)) |minilog| _ = minilog.render(theme);
    if (self.find_in_hidden_bar(Filestate.ButtonType)) |filestate| _ = filestate.render(theme);
    self.render_mini_mode_overlay(theme);
    return widgets_more or views_more;
}

fn render_mini_mode_overlay(self: *Self, theme: *const Widget.Theme) void {
    if (tui.mini_mode()) |mini_mode| if (self.mini_mode_needs_overlay()) {
        return self.mini_mode_overlay.render(self.allocator, theme, self.hidden_bar_area(), mini_mode) catch
            self.mini_mode_overlay.hide();
    };
    self.mini_mode_overlay.hide();
}

pub fn mini_mode_needs_overlay(self: *const Self) bool {
    return self.find_in_bars(Filestate.ButtonType, .visible) == null or
        self.find_in_bars(Modestate.ButtonType, .visible) == null;
}

pub fn find_in_hidden_bar(self: *const Self, T: type) ?*T {
    return self.find_in_bars(T, .hidden);
}

fn find_in_bars(self: *const Self, T: type, state: enum { hidden, visible }) ?*T {
    const Ctx = struct {
        found: ?*T = null,
        fn find(ctx_: *anyopaque, w: Widget, _: Widget.WalkEvent) bool {
            const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
            ctx.found = w.dynamic_cast(T) orelse return false;
            return true;
        }
    };
    var ctx: Ctx = .{};
    for ([_]?Widget{ self.top_bar, self.bottom_bar }) |bar|
        if (bar) |w| if (is_bar_hidden(w) == (state == .hidden)) if (w.walk(&ctx, Ctx.find)) break;
    return ctx.found;
}

pub fn show_link_line(self: *Self, text: []const u8, area: Box) void {
    const owned = self.allocator.dupe(u8, text) catch return;
    self.hide_link_line();
    self.link_line = .{ .text = owned, .area = area };
    tui.need_render(@src());
}

pub fn hidden_bar_area(self: *const Self) Box {
    var area: Box = .from(tui.plane());
    const window = tui.window_frame();
    const editors = self.editor_area_frame();
    area.frame = if (editors.h >= self.plane.cell_y())
        .{ .x = window.x, .y = window.y, .w = window.w, .h = editors.y + editors.h - window.y }
    else
        window;
    return area;
}

pub fn editor_area_of(self: *const Self, plane: Plane) Box {
    var area = OverlayLine.area_of(plane);
    const editors = self.editor_area_frame();
    area.frame.h = @min(area.frame.y + area.frame.h, editors.y + editors.h) - area.frame.y;
    return area;
}

pub fn hide_link_line(self: *Self) void {
    const line = self.link_line orelse return;
    self.allocator.free(line.text);
    self.link_line = null;
    tui.need_render(@src());
}

pub fn link_line_shown(self: *const Self) bool {
    return self.link_line != null;
}

pub fn handle_resize(self: *Self, pos: Box) void {
    self.update_panes_layout() catch {};
    self.plane = tui.plane();
    self.bottom_area.update_layout_for_resize();
    self.widgets.handle_resize(pos);
    self.floating_views.resize(pos);
}

pub fn box(self: *const Self) Box {
    return Box.from(self.plane);
}

pub fn editor_area_frame(self: *const Self) Layer.Frame {
    const views = self.views_widget.plane.frame();
    const panes = self.panes_widget.plane.frame();
    const bar_offset: i32 = if (self.bottom_bar) |bar| if (bar.dynamic_cast(tui.WidgetLayerBox)) |layer| layer.offset_px_y else 0 else 0;
    const bottom = if (self.widgets.trailing_frame_px()) |trailing| trailing.y + bar_offset else panes.y + panes.h;
    const window = tui.window_frame();
    const right = if (window.w - (views.x + views.w) < self.plane.cell_x()) window.w else views.x + views.w;
    return .{ .x = views.x, .y = panes.y, .w = right - views.x, .h = bottom - panes.y };
}

pub fn active_panel_plane(self: *const Self) ?Plane {
    return self.bottom_area.active_plane();
}

pub fn panel_tab_style(self: *const Self) *const @import("status/tabs.zig").Style {
    return &self.bottom_area.tab_style;
}

fn panel_maximized(ctx: *anyopaque, maximized: bool) void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.bars_hidden = maximized;
    self.update_menu_bar_visibility();
    self.update_bars_visibility();
}

pub fn update_menu_bar_visibility(self: *Self) void {
    set_bar_hidden(self.menu_bar_layer, self.bars_hidden or tui.config().show_menu != .bar);
}

fn update_bars_visibility(self: *Self) void {
    set_bar_hidden(self.top_bar, self.bars_hidden or self.top_bar_hidden);
    set_bar_hidden(self.bottom_bar, self.bars_hidden or self.bottom_bar_hidden);
}

fn is_bar_hidden(bar: ?Widget) bool {
    const bar_ = bar orelse return false;
    const layer = bar_.dynamic_cast(tui.WidgetLayerBox) orelse return false;
    return layer.layout_override != null;
}

fn set_bar_hidden(bar: ?Widget, hidden: bool) void {
    const bar_ = bar orelse return;
    const layer = bar_.dynamic_cast(tui.WidgetLayerBox) orelse return;
    layer.layout_override = if (hidden) .{ .static = 0 } else null;
}

fn handle_bottom_bar_event(self: *Self, _: tp.pid_ref, m: tp.message) tp.result {
    var coord: MouseEvent.Coord = undefined;
    if (try m.match(.{ MouseEvent.Type.drag, MouseEvent.Button.left, tp.extract(&coord), tp.any })) {
        tui.rdr().request_mouse_cursor(.@"ns-resize", true);
        self.bottom_bar_primary_drag(coord.y);
    } else if (try m.match(.{ MouseEvent.Type.release, MouseEvent.Button.left, tp.any, tp.any })) {
        self.bottom_bar_drag = null;
        self.set_bottom_bar_offset(0);
        tui.reset_hover(@src());
        tui.refresh_hover(@src());
    }
}

fn bottom_bar_primary_drag(self: *Self, y: i32) void {
    const bar = self.bottom_bar orelse return;
    const ch: i32 = @max(1, self.plane.cell_y());
    const drag = self.bottom_bar_drag orelse blk: {
        _, const top = bar.plane.global_origin_px();
        const height: i32 = @intCast(self.bottom_area.current_height());
        const press_y = if (tui.get_drag_press_coord()) |press| press.y else y;
        self.bottom_bar_drag = .{
            .bottom = top + (height + 1) * ch,
            .offset = std.math.clamp(press_y - top, 0, ch - 1),
        };
        break :blk self.bottom_bar_drag.?;
    };
    const size = drag.bottom - (y - drag.offset);
    self.bottom_area.set_height_abs(@intCast(@max(1, @divFloor(size, ch) - 1)));
    if (build_options.gui) {
        const height: i32 = @intCast(self.bottom_area.current_height());
        self.set_bottom_bar_offset(if (self.bottom_area.is_maximized()) 0 else @max(0, size - (height + 1) * ch));
    }
}

fn set_bottom_bar_offset(self: *Self, offset: i32) void {
    const bar = (self.bottom_bar orelse return).dynamic_cast(tui.WidgetLayerBox) orelse return;
    if (bar.offset_px_y == -offset) return;
    bar.offset_px_y = -offset;
    tui.need_render(@src());
}

pub fn get_panel_height(self: *Self) usize {
    return self.bottom_area.get_height();
}

pub fn panel_top_row(self: *const Self) ?usize {
    if (!self.bottom_area.visible()) return null;
    const area = self.editor_area_frame();
    const bar_rows: i32 = if (self.bottom_bar == null or is_bar_hidden(self.bottom_bar)) 0 else 1;
    return @intCast(@divFloor(area.y + area.h, @max(1, self.plane.cell_y())) + bar_rows);
}

pub fn is_panel_maximized(self: *const Self) bool {
    return self.bottom_area.is_maximized();
}

pub const PanelToggleMode = PanelArea.ToggleMode;

fn toggle_panel_view(self: *Self, view: anytype, mode: PanelToggleMode) !void {
    return self.toggle_panel_view_with_args(view, mode, .empty());
}

fn toggle_panel_view_with_args(self: *Self, view: anytype, mode: PanelToggleMode, ctx: command.Context) !void {
    _ = try self.bottom_area.toggle(view, mode, ctx);
}

fn toggle_focusable_panel_view(self: *Self, comptime view: type, mode: PanelToggleMode) !void {
    const v = try self.bottom_area.toggle(view, mode, .empty()) orelse return;
    if (self.bottom_area.is_maximized()) v.focus();
}

fn show_panel_view(self: *Self, comptime view: type, ctx: command.Context) !*view {
    return (try self.bottom_area.toggle(view, .enable, ctx)) orelse error.PanelNotFound;
}

fn terminal_panel(self: *Self, vt: *const Vt) ?PanelArea.Found {
    return self.bottom_area.find_panel_where(terminal_view, vt, terminal_view.is_vt);
}

pub fn is_terminal_visible(self: *Self, vt: *const Vt) bool {
    if (!self.bottom_area.visible()) return false;
    const f = self.terminal_panel(vt) orelse return false;
    return f.group.is_active(f.panel.id);
}

fn terminal_view_of(self: *Self, vt: *const Vt) ?*terminal_view {
    const f = self.terminal_panel(vt) orelse return null;
    return f.panel.cast(terminal_view);
}

fn current_terminal(self: *Self) ?*terminal_view {
    return self.bottom_area.current_of(terminal_view);
}

fn open_terminal_panel(self: *Self, vt: *Vt, opts: PanelArea.OpenOptions) !*terminal_view {
    if (self.terminal_panel(vt)) |f| {
        if (opts.target == .new_group) try self.bottom_area.move_to_new_group(f);
        if (opts.activate) self.bottom_area.activate(f.panel.id) else if (opts.show) self.bottom_area.show();
        const tv = f.panel.cast(terminal_view) orelse return error.PanelNotFound;
        if (opts.focus) tv.focus();
        return tv;
    }
    return self.bottom_area.create_panel(terminal_view, .{vt}, opts);
}

fn run_in_terminal(self: *Self, ctx: command.Context) !?*terminal_view {
    if (!conpty_downloader.allow_new_terminal()) return null;
    const vt = try Vt.Manager.run(root.get_io(), self.allocator, ctx, 24, 80);
    return self.open_terminal_panel(vt, .{ .focus = true });
}

fn show_current_terminal(self: *Self) !?*terminal_view {
    if (self.current_terminal()) |tv| return self.open_terminal_panel(tv.vt, .{});
    return self.run_in_terminal(.empty());
}

fn switch_terminal_vt(self: *Self, dir: enum { next, previous }) !void {
    const cur = self.current_terminal() orelse {
        _ = try self.run_in_terminal(.empty());
        return;
    };
    const target = switch (dir) {
        .next => Vt.Manager.next(cur.vt),
        .previous => Vt.Manager.prev(cur.vt),
    } orelse cur.vt;
    _ = try self.open_terminal_panel(target, .{ .focus = true });
}

fn close_terminal_panels(self: *Self) void {
    while (self.bottom_area.find_panel(terminal_view)) |f| self.bottom_area.remove(f, .never);
}

fn close_info_panels(self: *Self) void {
    while (self.bottom_area.find_panel(info_view)) |f| self.bottom_area.remove(f, .never);
    while (self.bottom_area.find_by_tag(info_view.preview_tag)) |f| self.bottom_area.remove(f, .never);
}

fn get_panel_view(self: *Self, comptime view: type) ?*view {
    return self.bottom_area.find_first(view);
}

fn has_panel_view(self: *Self, comptime view: type) bool {
    return self.bottom_area.has(view);
}

fn is_panel_view_showing(self: *Self, comptime view: type) bool {
    return self.bottom_area.is_showing(view);
}

fn focused_panel(self: *Self) ?Panel {
    const g = self.bottom_area.focused_group() orelse return null;
    if (!g.is_focused()) return null;
    return g.active();
}

pub fn focused_panel_mode(self: *Self) ?*const keybind.Mode {
    return (self.focused_panel() orelse return null).mode();
}

fn leave_maximized_panel(self: *Self) void {
    if (self.focused_panel() == null) return;
    if (self.bottom_area.is_maximized()) self.bottom_area.hide();
}

fn scroll_focused_panel(self: *Self, action: Panel.ScrollAction) void {
    if (self.focused_panel()) |p| p.scroll(action);
}

pub const TerminalStatus = struct {
    title: []const u8,
    index: usize,
    count: usize,
    icon: []const u8 = "",
    color: u24 = 0,
};

pub fn active_terminal_title(self: *Self) ?TerminalStatus {
    const tv = self.current_terminal() orelse return null;
    if (!tv.panel_input.focused and !tui.is_deferred_keyboard_focus(Widget.to(tv))) return null;
    const pos = @import("Vt.zig").Manager.position(tv.vt) orelse return null;
    const title = tv.get_title();
    const profile = tv.vt.get_profile();
    return .{
        .title = if (title.len > 0) title else "(none)",
        .index = pos.index,
        .count = pos.count,
        .icon = if (profile) |p| p.icon else "",
        .color = if (profile) |p| p.color else 0,
    };
}

pub fn is_any_panel_view_showing(self: *Self) bool {
    return self.bottom_area.visible();
}

pub fn hide_info_view_panel(self: *Self) void {
    self.toggle_panel_view(info_view, .disable) catch {};
}

pub const DeletedBufferAction = enum { discard, save_and_close, save_and_delete };

pub fn confirm_close_deleted_buffers(self: *Self, buffers: []const *Buffer, on_save: DeletedBufferAction) command.Result {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(self.allocator);
    var message: std.Io.Writer.Allocating = .init(self.allocator);
    defer message.deinit();
    try message.writer.writeAll(if (buffers.len == 1) "File was deleted on disk!" else "Files were deleted on disk!");
    for (buffers) |buffer| {
        try paths.append(self.allocator, buffer.get_file_path());
        try message.writer.print("\n{s}", .{buffer.get_file_path()});
    }
    var discard: std.Io.Writer.Allocating = .init(self.allocator);
    defer discard.deinit();
    try cbor.writeValue(&discard.writer, .{ "cmd", "close_deleted_buffers", .{ DeletedBufferAction.discard, paths.items } });
    var save: std.Io.Writer.Allocating = .init(self.allocator);
    defer save.deinit();
    try cbor.writeValue(&save.writer, .{ "cmd", "close_deleted_buffers", .{ on_save, paths.items } });
    return tui.open_confirm(.{
        .message = message.written(),
        .choices = &.{
            .{ .label = "Discard", .action = .{ .bytes = discard.written() }, .severity = .err },
            .{ .label = "Save", .action = .{ .bytes = save.written() } },
        },
    });
}

fn save_buffer_then(self: *Self, buffer: *Buffer, then: []const u8) !void {
    const file_path = buffer.get_file_path();
    if (self.get_editor_for_buffer(buffer)) |editor| if (editor.buffer == buffer)
        return editor.save_file(.fmt(.{ "then", .{ then, .{file_path} } }));
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    self.buffer_manager.save(buffer, .{ .then = .{ .bytes = try cbor.fmtBuf(&buf, .{ "cmd", then, .{file_path} }) } }) catch |e|
        return tp.exit_error(e, @errorReturnTrace());
}

fn check_all_not_dirty(self: *const Self) command.Result {
    if (self.buffer_manager.is_dirty())
        return tp.exit("unsaved changes");
}

fn open_profile_buffer(self: *Self, now: std.Io.Timestamp, file_name: []const u8, profile: Vt.Profile) command.Result {
    var conf: std.Io.Writer.Allocating = .init(self.allocator);
    defer conf.deinit();
    root.write_config_to_writer_no_header(Vt.Profile, profile, &conf.writer) catch {};
    try self.create_editor(now);
    try command.executeName("open_scratch_buffer", command.fmt(.{ file_name, conf.written(), "conf" }));
    if (self.get_active_buffer()) |buffer| {
        self.buffer_manager.mark_not_ephemeral(buffer);
        buffer.mark_dirty();
    }
    self.location_update_from_editor();
}

fn check_no_busy_terminals(_: *const Self) command.Result {
    if (Vt.Manager.any_busy_terminals())
        return tp.exit("terminal is busy");
}

fn open_style_config(self: *Self, Style: type, now: std.Io.Timestamp) command.Result {
    var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
    const file_name = try root.get_config_file_name(Style, &file_name_buffer);
    const style, const style_bufs: ?*std.heap.ArenaAllocator = if (root.exists_config(Style)) blk: {
        const style, const style_bufs = root.read_config(Style, self.allocator);
        break :blk .{ style, style_bufs };
    } else .{ Style{}, null };
    defer root.free_config(self.allocator, style_bufs);
    var conf: std.Io.Writer.Allocating = .init(self.allocator);
    defer conf.deinit();
    root.write_config_to_writer(Style, style, &conf.writer) catch {};
    tui.reset_drag_context();
    try self.create_editor(now);
    try command.executeName("open_scratch_buffer", command.fmt(.{
        file_name,
        conf.written(),
        "conf",
    }));
    if (self.get_active_buffer()) |buffer| self.buffer_manager.mark_not_ephemeral(buffer);
    self.location_update_from_editor();
}

const cmds = struct {
    pub const Target = Self;
    const Ctx = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn save_all(_: *Self, _: Ctx) Result {
        if (tui.get_buffer_manager()) |bm|
            bm.save_all(.{}) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }
    pub const save_all_meta: Meta = .{ .description = "Save all changed files" };

    pub fn quit(self: *Self, ctx: Ctx) Result {
        try self.check_no_busy_terminals();
        var save_buf: [64]u8 = undefined;
        var quit_buf: [64]u8 = undefined;
        if (self.buffer_manager.is_dirty()) {
            var message_buf: [64]u8 = undefined;
            const count = self.buffer_manager.count_dirty_buffers();
            return tui.open_confirm(.{
                .message = std.fmt.bufPrint(&message_buf, "{d} file{s} with unsaved changes", .{ count, if (count == 1) "" else "s" }) catch "unsaved changes",
                .choices = &.{
                    .{ .label = "Save all and quit", .action = .{ .bytes = cbor.fmt(&save_buf, .{ "cmd", "save_all_and_quit" }) } },
                    .{ .label = "Quit without saving", .action = .{ .bytes = cbor.fmt(&quit_buf, .{ "cmd", "quit_without_saving" }) }, .severity = .err },
                },
            });
        }
        const confirm = if (build_options.gui) tui.config().confirm_quit_gui else tui.config().confirm_quit_tui;
        if (!confirm) return quit_confirmed(self, ctx);
        return tui.open_confirm(.{
            .message = "Quit flow?",
            .choices = &.{.{ .label = "Quit", .action = .{ .bytes = cbor.fmt(&quit_buf, .{ "cmd", "quit_confirmed" }) }, .default = true }},
        });
    }
    pub const quit_meta: Meta = .{ .description = "Quit" };

    pub fn save_all_and_quit(self: *Self, _: Ctx) Result {
        var buf: [64]u8 = undefined;
        self.buffer_manager.save_all(.{ .then = .{ .bytes = cbor.fmt(&buf, .{ "cmd", "quit_confirmed" }) } }) catch |e|
            return tp.exit_error(e, @errorReturnTrace());
    }
    pub const save_all_and_quit_meta: Meta = .{ .description = "Save all and quit" };

    pub fn quit_confirmed(self: *Self, _: Ctx) Result {
        try self.check_all_not_dirty();
        try self.check_no_busy_terminals();
        Vt.Manager.snapshot_alt_screens();
        try tp.self_pid().send("quit");
    }
    pub const quit_confirmed_meta: Meta = .{};

    pub fn quit_without_saving(self: *Self, _: Ctx) Result {
        self.buffer_manager.discard_all();
        try tp.self_pid().send("quit");
    }
    pub const quit_without_saving_meta: Meta = .{ .description = "Quit without saving" };

    pub fn editorconfig_confirm(self: *Self, ctx: Ctx) Result {
        var abs_path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&abs_path)}))
            return;
        const entry = tui.editorconfig_trust().asking orelse return;
        const sep = std.mem.indexOfScalar(u8, entry, ' ') orelse return;
        var message: std.Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        try message.writer.print("Trust this {s} from .editorconfig?\n{s}\n\n", .{ entry[0..sep], project_manager.abbreviate_home(&home_buf, abs_path) });
        try write_wrapped(&message.writer, entry[sep + 1 ..], 72, 8);
        var trust: std.Io.Writer.Allocating = .init(self.allocator);
        defer trust.deinit();
        try cbor.writeValue(&trust.writer, .{ "cmd", "editorconfig_trust", .{entry} });
        var reject: std.Io.Writer.Allocating = .init(self.allocator);
        defer reject.deinit();
        try cbor.writeValue(&reject.writer, .{ "cmd", "editorconfig_reject", .{entry} });
        return tui.open_confirm(.{
            .message = message.written(),
            .choices = &.{.{ .label = "Trust and remember", .action = .{ .bytes = trust.written() }, .severity = .warning }},
            .cancel_label = "Don't trust",
            .on_cancel = .{ .bytes = reject.written() },
        });
    }
    pub const editorconfig_confirm_meta: Meta = .{ .arguments = &.{.string} };

    pub fn editorconfig_trust(self: *Self, ctx: Ctx) Result {
        return self.editorconfig_answer(ctx, .trusted);
    }
    pub const editorconfig_trust_meta: Meta = .{ .arguments = &.{.string} };

    pub fn editorconfig_reject(self: *Self, ctx: Ctx) Result {
        return self.editorconfig_answer(ctx, .rejected);
    }
    pub const editorconfig_reject_meta: Meta = .{ .arguments = &.{.string} };

    pub fn save_session(self: *Self, _: Ctx) Result {
        const logger = log.logger("session");
        defer logger.deinit();
        logger.print("saving session...", .{});
        try self.write_restore_info();
        logger.print("session saved", .{});
    }
    pub const save_session_meta: Meta = .{ .description = "Save session" };

    pub fn save_session_quiet(self: *Self, _: Ctx) Result {
        try self.write_restore_info();
    }
    pub const save_session_quiet_meta: Meta = .{};

    pub fn save_session_and_quit(self: *Self, _: Ctx) Result {
        Vt.Manager.snapshot_alt_screens();
        try self.write_restore_info();
        try tp.self_pid().send("quit");
    }
    pub const save_session_and_quit_meta: Meta = .{ .description = "Save session and quit" };

    pub fn open_project_cwd(self: *Self, _: Ctx) Result {
        if (try self.open_project(".")) |state|
            try self.restore_state(state, root.get_now());
        if (self.top_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
        if (self.bottom_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
    }
    pub const open_project_cwd_meta: Meta = .{};

    pub fn open_project_dir(self: *Self, ctx: Ctx) Result {
        var project_dir: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&project_dir)}))
            return;
        if (try self.open_project(project_dir)) |state|
            try self.restore_state(state, root.get_now());
        const project = tp.env.get().str("project");
        tui.rdr().set_terminal_working_directory(project);
        if (self.top_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
        if (self.bottom_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
    }
    pub const open_project_dir_meta: Meta = .{ .arguments = &.{.string} };

    pub fn close_project(_: *Self, ctx: Ctx) Result {
        var project_dir: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&project_dir)}))
            return;
        project_manager.close(project_dir) catch |e| switch (e) {
            error.CloseCurrentProject => {
                const logger = log.logger("project");
                defer logger.deinit();
                logger.print_err("project", "cannot close current project", .{});
            },
            else => return e,
        };
    }
    pub const close_project_meta: Meta = .{ .arguments = &.{.string} };

    pub fn change_project(self: *Self, ctx: Ctx) Result {
        const logger = log.logger("change_project");
        defer logger.deinit();
        var project_dir: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&project_dir)}))
            return;
        try self.check_all_not_dirty();
        try self.check_no_busy_terminals();
        Vt.Manager.snapshot_alt_screens();

        {
            var state_writer: std.Io.Writer.Allocating = .init(self.allocator);
            defer state_writer.deinit();
            try self.write_state(&state_writer.writer);
            try state_writer.writer.flush();
            const old_project = tp.env.get().str("project");
            const state = try state_writer.toOwnedSlice();
            try self.project_view_states.store(old_project, state);
            logger.print("stored project state for: {s} ({d} bytes)", .{ old_project, state.len });
        }
        self.info_history_.reset();

        {
            const buffers = try self.buffer_manager.list_unordered(self.allocator);
            defer self.allocator.free(buffers);
            for (buffers) |buffer| buffer_lsp.close(buffer);
        }

        const project_state = try self.open_project(project_dir);

        {
            self.quit_on_document_close = false;
            self.quit_on_terminal_exit = false;
            self.closing_project = true;
            defer self.closing_project = false;
            self.close_terminal_panels();
            self.close_info_panels();
            terminal_view.shutdown_all();
            try close_splits(self, .empty_from(ctx));
            try self.close_all_editors(.empty_from(ctx));
            self.delete_all_buffers();
            self.hide_filelist();
            self.filelists.reset();
            const file_store = self.buffer_manager.take_file_store();
            self.buffer_manager.deinit();
            self.buffer_manager = Buffer.Manager.init(self.allocator, tui.config().retain_symlinks);
            self.set_edit_set_applier();
            self.set_shown_hook();
            self.set_save_all_hook();
            if (file_store) |store| self.buffer_manager.set_file_store(store);
            tui.clear_probe_cache();
        }

        const project = tp.env.get().str("project");
        tui.rdr().set_terminal_working_directory(project);
        if (project_state) |state| {
            logger.print("restoring {d} bytes of project state for: {s}", .{ state.len, project });
            try self.restore_state(state, root.get_now());
        } else {
            logger.print("no project state to restore for: {s}", .{project});
        }

        if (self.top_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
        if (self.bottom_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
        _ = try self.widgets_widget.msg(.{"splits_updated"});
    }
    pub const change_project_meta: Meta = .{ .arguments = &.{.string} };

    pub fn navigate_split_vertical(self: *Self, ctx: Ctx) Result {
        try command.executeName("add_split", .empty_from(ctx));
        try navigate(self, ctx);
    }
    pub const navigate_split_vertical_meta: Meta = .{ .arguments = &.{.object} };

    pub fn navigate(self: *Self, ctx: Ctx) Result {
        tui.reset_drag_context();
        self.leave_maximized_panel();
        const frame = tracy.initZone(@src(), .{ .name = "navigate" });
        defer frame.deinit();
        var file: ?[]const u8 = null;
        var file_name: []const u8 = undefined;
        var line: ?i64 = null;
        var column: ?i64 = null;
        var offset: ?i64 = null;
        var goto_args: []const u8 = &.{};
        var track: BufferManager.Track = .none;

        var args = ctx.args;
        var arg: cbor.Raw = .empty;
        // unwrap a single value if args is an array, otherwise we just use the scalar arg
        if (try args.match(.{tp.extract(&arg)})) args = .{ .buf = arg.bytes };

        var iter = args.buf;
        if (cbor.decodeMapHeader(&iter)) |len_| {
            var len = len_;
            while (len > 0) : (len -= 1) {
                var field_name: []const u8 = undefined;
                if (!try cbor.matchString(&iter, &field_name))
                    return error.InvalidNavigateArgumentFieldName;
                if (std.mem.eql(u8, field_name, "line")) {
                    if (!try cbor.matchValue(&iter, cbor.extract(&line)))
                        return error.InvalidNavigateLineArgument;
                } else if (std.mem.eql(u8, field_name, "column")) {
                    if (!try cbor.matchValue(&iter, cbor.extract(&column)))
                        return error.InvalidNavigateColumnArgument;
                } else if (std.mem.eql(u8, field_name, "file")) {
                    if (!try cbor.matchValue(&iter, cbor.extract(&file)))
                        return error.InvalidNavigateFileArgument;
                } else if (std.mem.eql(u8, field_name, "goto")) {
                    if (!try cbor.matchValue(&iter, cbor.extract_cbor(&goto_args)))
                        return error.InvalidNavigateGotoArgument;
                } else if (std.mem.eql(u8, field_name, "offset")) {
                    if (!try cbor.matchValue(&iter, cbor.extract(&offset)))
                        return error.InvalidNavigateOffsetArgument;
                } else if (std.mem.eql(u8, field_name, "track")) {
                    if (!try cbor.matchValue(&iter, cbor.extract(&track)))
                        return error.InvalidNavigateTrackArgument;
                } else {
                    try cbor.skipValue(&iter);
                }
            }
        } else |_| if (args.match(tp.extract(&file_name)) catch false) {
            file = file_name;
        } else return error.InvalidNavigateArgument;

        if (tp.env.get().str("project").len == 0) {
            try open_project_cwd(self, .empty_from(ctx));
        }

        const listener: ?BufferManager.Listener = if (ctx.reply) |reply|
            .{ .id = reply.id, .track = track, .target = .{ .process = reply.piid } }
        else
            null;

        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const f_ = project_manager.normalize_file_path(file orelse return, &file_path_buf);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const f = project_manager.expand_home(self.allocator, &buf, f_);
        self.block_navigate_render();
        errdefer self.unblock_navigate_render();
        const view = self.get_view_for_file(f);
        const have_editor_metadata = if (self.buffer_manager.get_buffer_for_file(f)) |_| true else false;

        const is_excluded = tui.is_restore_last_cursor_position_excluded(f);

        if (is_excluded and view == null and line == null and offset == null and goto_args.len == 0) {
            line = 1;
            column = 1;
        }

        if (tui.config().restore_last_cursor_position and
            !is_excluded and
            view == null and
            !have_editor_metadata and
            line == null and
            offset == null)
        {
            const ctx_: struct {
                allocator: std.mem.Allocator,
                from: tp.pid,
                path: []const u8,
                goto_args: []const u8,
                listener: ?BufferManager.Listener,

                pub fn deinit(ctx_: *@This()) void {
                    ctx_.from.deinit();
                    ctx_.allocator.free(ctx_.path);
                    ctx_.allocator.free(ctx_.goto_args);
                }
                pub fn receive(ctx_: @This(), rsp: tp.message) !void {
                    var line_: ?i64 = null;
                    var column_: ?i64 = null;
                    _ = try cbor.match(rsp.buf, .{ tp.extract(&line_), tp.extract(&column_) });
                    if (ctx_.listener) |l|
                        try ctx_.from.send(.{ "navigate_complete", ctx_.path, ctx_.goto_args, line_, column_, null, l.track, l.target.process, l.id })
                    else
                        try ctx_.from.send(.{ "navigate_complete", ctx_.path, ctx_.goto_args, line_, column_, null });
                }
            } = .{
                .allocator = self.allocator,
                .from = tp.self_pid().clone(),
                .path = try self.allocator.dupe(u8, f),
                .goto_args = try self.allocator.dupe(u8, goto_args),
                .listener = listener,
            };

            try project_manager.get_mru_position(self.allocator, f, ctx_);
            self.pending_navigations += 1;
            if (listener != null) ctx.set_async_response();
            return;
        }

        return cmds.navigate_complete(self, view, f, goto_args, line, column, offset, listener, .{ .command = ctx }, ctx.now);
    }
    pub const navigate_meta: Meta = .{ .arguments = &.{.any} };

    const NavigateResponse = union(enum) { command: Ctx, deferred };

    fn navigate_complete(
        self: *Self,
        view: ?usize,
        f: []const u8,
        goto_args: []const u8,
        line: ?i64,
        column: ?i64,
        offset: ?i64,
        listener: ?BufferManager.Listener,
        response: NavigateResponse,
        now: std.Io.Timestamp,
    ) Result {
        errdefer self.unblock_navigate_render();
        if (view) |n| try self.focus_view(n);

        const different_file = if (self.get_active_file_path()) |active_file_path| !std.mem.eql(u8, active_file_path, f) else true;

        if (view == null or different_file) {
            if (self.buffer_manager.needs_load(f)) {
                var then_buf: [tp.max_message_size]u8 = undefined;
                var on_error_buf: [tp.max_message_size]u8 = undefined;
                const then: cbor.Raw, const on_error: cbor.Raw = if (listener) |l| .{
                    .{ .bytes = cbor.fmt(&then_buf, .{ "navigate_complete", f, goto_args, line, column, offset, l.track, l.target.process, l.id }) },
                    .{ .bytes = cbor.fmt(&on_error_buf, .{ "navigate_failed", f, l.track, l.target.process, l.id }) },
                } else .{
                    .{ .bytes = cbor.fmt(&then_buf, .{ "navigate_complete", f, goto_args, line, column, offset }) },
                    .{ .bytes = cbor.fmt(&on_error_buf, .{"navigate_failed"}) },
                };
                try self.buffer_manager.load(f, .{ .then = then, .on_error = on_error });
                self.pending_navigations += 1;
                if (listener != null) switch (response) {
                    .command => |ctx| ctx.set_async_response(),
                    .deferred => {},
                };
                return;
            }
            if (self.get_active_editor()) |editor| {
                editor.send_editor_jump_source() catch {};
            }
            try self.create_editor(now);
            try command.executeName("open_buffer_from_file", command.fmt(.{f}));
        }
        if (goto_args.len != 0) {
            try command.executeName("goto_line_and_column", .init(.{ .buf = goto_args }));
        } else if (line) |l| {
            try command.executeName("goto_line", command.fmt(.{l}));
            if (view == null)
                try command.executeName("scroll_view_center", .empty());
            if (column) |col|
                try command.executeName("goto_column", command.fmt(.{col}));
        } else if (offset) |o| {
            try command.executeName("goto_byte_offset", command.fmt(.{o}));
            if (view == null)
                try command.executeName("scroll_view_center", .empty());
        }
        tui.need_render(@src());
        self.location_update_from_editor();
        self.unblock_navigate_render();
        const l = listener orelse return;
        if (l.track != .none) if (self.buffer_manager.get_buffer_for_file(f)) |buffer| {
            try self.buffer_manager.add_listener(buffer, l);
            _ = l.send(.{ "navigation", "complete", buffer.id, buffer.get_file_path() });
        };
        if (response == .deferred) _ = l.send("ok");
    }

    pub fn open_help(self: *Self, ctx: Ctx) Result {
        tui.reset_drag_context();
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "help", @embedFile("help.md"), "markdown" }));
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const open_help_meta: Meta = .{ .description = "Open help" };

    pub fn markdown_debug_dump(self: *Self, ctx: Ctx) Result {
        const editor = self.get_active_editor() orelse return;
        const buffer = editor.buffer orelse return;
        const source = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
        const sdoc = try richdoc.markdown.parse(self.allocator, source, tui.query_cache());
        defer self.allocator.free(sdoc.raw.bytes);
        const sdoc_json = try richdoc.debug.json(self.allocator, sdoc.raw);
        defer self.allocator.free(sdoc_json);
        const rdoc = try richdoc.render.from_sdoc(self.allocator, sdoc, info_view.render_theme(tui.theme()), tui.query_cache(), .{});
        defer self.allocator.free(rdoc.raw.bytes);
        const rdoc_json = try richdoc.debug.json(self.allocator, rdoc.raw);
        defer self.allocator.free(rdoc_json);
        const content = try std.mem.concat(self.allocator, u8, &.{ "{\"sdoc\": ", sdoc_json, ",\n\"rdoc\": ", rdoc_json, "}\n" });
        defer self.allocator.free(content);
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "markdown pipeline", content, "json" }));
        tui.need_render(@src());
    }
    pub const markdown_debug_dump_meta: Meta = .{ .description = "Debug: dump the markdown pipeline stages of the current buffer" };

    pub fn markdown_debug_preview(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return;
        const buffer = editor.buffer orelse return;
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try write_buffer_as_markdown(&content.writer, buffer);
        try self.set_info_content(.markdown, content.written(), .replace);
    }
    pub const markdown_debug_preview_meta: Meta = .{ .description = "Debug: show the current buffer in the info panel, as markdown or as a code block" };

    pub fn markdown_preview(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return;
        const buffer = editor.buffer orelse return;
        const source = buffer.get_file_path();
        const was_hidden = !self.bottom_area.visible();
        const preview = try self.show_preview(source);
        try self.refresh_preview(preview, buffer);
        preview.scroll_to_source(preview_anchor(editor, buffer));
        if (was_hidden) self.bottom_area.set_maximized(true);
        tui.need_render(@src());
    }
    pub const markdown_preview_meta: Meta = .{ .description = "Preview the current buffer as markdown" };

    pub fn markdown_preview_open(self: *Self, ctx: Ctx) Result {
        var path: []const u8 = undefined;
        var anchor: []const u8 = undefined;
        var line: usize = 0;
        if (!try ctx.args.match(.{ tp.extract(&path), tp.extract(&anchor), tp.extract(&line) }))
            return error.InvalidMarkdownPreviewOpenArgument;
        try self.open_preview_at(path, if (anchor.len > 0) anchor else null, if (line > 0) .{ .row = line - 1 } else null);
    }
    pub const markdown_preview_open_meta: Meta = .{ .arguments = &.{ .string, .string, .integer } };

    pub fn markdown_open_heading(self: *Self, ctx: Ctx) Result {
        var path: []const u8 = undefined;
        var anchor: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&path), tp.extract(&anchor) }))
            return error.InvalidMarkdownOpenHeadingArgument;
        const buffer = self.buffer_manager.get_buffer_for_file(path) orelse {
            // run again once the file is loaded
            var then: std.Io.Writer.Allocating = .init(self.allocator);
            defer then.deinit();
            try cbor.writeValue(&then.writer, .{ "cmd", "markdown_open_heading", .{ path, anchor } });
            return self.buffer_manager.load(path, .{ .then = .{ .bytes = then.written() } });
        };
        const content = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
        const sdoc = try richdoc.markdown.parse(self.allocator, content, tui.query_cache());
        defer self.allocator.free(sdoc.raw.bytes);
        if (try richdoc.anchors.heading_row(self.allocator, sdoc, anchor)) |row|
            try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = path, .line = row + 1 } })
        else
            try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = path } });
    }
    pub const markdown_open_heading_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn markdown_preview_loaded(self: *Self, ctx: Ctx) Result {
        var path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&path)}))
            return error.InvalidMarkdownPreviewLoadedArgument;
        const buffer = self.buffer_manager.get_buffer_for_file(path) orelse return;
        const f = self.bottom_area.find_tagged_where(info_view, info_view.preview_tag, path, info_view.is_preview_of) orelse return;
        const preview = f.panel.cast(info_view) orelse return;
        const has_editor = self.get_editor_for_buffer(buffer) != null;
        if (!buffer.file_exists) {
            self.bottom_area.remove(f, .never);
            if (!has_editor) self.buffer_manager.delete_buffer(buffer);
            const logger = log.logger("markdown_preview");
            defer logger.deinit();
            return logger.print_err("open", "{s} not found", .{path});
        }
        if (!has_editor) self.buffer_manager.close_buffer(buffer);
        if (buffer.file_type_name == null) {
            const content = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
            if (file_type_config.guess_file_type(path, content)) |ft| {
                buffer.file_type_name = ft.name;
                buffer.file_type_icon = ft.icon;
                buffer.file_type_color = ft.color;
            }
        }
        try self.refresh_preview(preview, buffer);
        preview.resolve_heading_anchor();
        tui.need_render(@src());
    }
    pub const markdown_preview_loaded_meta: Meta = .{ .arguments = &.{.string} };

    pub fn markdown_preview_sync(self: *Self, _: Ctx) Result {
        self.bottom_area.each_tagged(info_view, info_view.preview_tag, self, sync_preview);
    }
    pub const markdown_preview_sync_meta: Meta = .{};

    pub fn info_open_in_editor(self: *Self, ctx: Ctx) Result {
        const info = (self.focused_panel() orelse return).cast(info_view) orelse return;
        if (info.source) |source|
            return tp.self_pid().send(.{ "cmd", "navigate", .{ .file = source } });
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try info.write_markdown(&content.writer);
        tui.reset_drag_context();
        self.leave_maximized_panel();
        tui.clear_keyboard_focus();
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ info.panel_title(), content.written(), "markdown" }));
        tui.need_render(@src());
    }
    pub const info_open_in_editor_meta: Meta = .{ .description = "Open in editor" };

    pub fn toggle_markdown_preview_file_links(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.markdown_preview_file_links = !config.markdown_preview_file_links;
        const logger = log.logger("markdown_preview");
        defer logger.deinit();
        defer logger.print("file links {s}", .{if (config.markdown_preview_file_links) "on" else "off"});
        try tui.save_config();
        try tp.self_pid().send(.{ "cmd", "markdown_preview_sync" });
    }
    pub const toggle_markdown_preview_file_links_meta: Meta = .{ .description = "Toggle file links in markdown previews" };

    pub fn toggle_info_code_overflow(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.info_code_overflow = switch (config.info_code_overflow) {
            .wrap => .scroll,
            .scroll => .wrap,
        };
        const logger = log.logger("markdown_preview");
        defer logger.deinit();
        defer logger.print("long code lines {s}", .{@tagName(config.info_code_overflow)});
        try tui.save_config();
        tui.resize();
        if (tui.get_active_editor()) |editor| editor.refresh_info_box();
    }
    pub const toggle_info_code_overflow_meta: Meta = .{ .description = "Toggle wrapping of code lines in markdown previews" };

    pub fn markdown_preview_sync_disk(self: *Self, _: Ctx) Result {
        self.bottom_area.each_tagged(info_view, info_view.preview_tag, self, sync_preview_disk);
    }
    pub const markdown_preview_sync_disk_meta: Meta = .{};

    pub fn open_font_test_text(self: *Self, ctx: Ctx) Result {
        tui.reset_drag_context();
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "font test", @import("fonts.zig").font_test_text, "text" }));
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const open_font_test_text_meta: Meta = .{ .description = "Open font glyph test text" };

    pub fn open_version_info(self: *Self, ctx: Ctx) Result {
        tui.reset_drag_context();
        try self.create_editor(ctx.now);
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try write_version_info(self.allocator, &content.writer);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "version", content.written(), "gitcommit" }));
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const open_version_info_meta: Meta = .{ .description = "Version" };

    pub fn get_version_info(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try write_version_info(self.allocator, &content.writer);
        try send_lines(reply, std.mem.trimEnd(u8, content.written(), "\n"), 1, std.math.maxInt(usize));
    }
    pub const get_version_info_meta: Meta = .{};

    fn write_version_info(allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        try writer.writeAll(root.version_info);
        if (!std.mem.endsWith(u8, root.version_info, "\n")) try writer.writeByte('\n');
        try @import("environment_info.zig").write(allocator, writer);
    }

    pub fn open_config(_: *Self, _: Ctx) Result {
        var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file_name = try root.get_config_file_name(@import("config"), &file_name_buffer);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_config_meta: Meta = .{ .description = "Edit configuration" };

    pub fn open_gui_config(_: *Self, _: Ctx) Result {
        var file_name_buffer: [std.posix.PATH_MAX]u8 = undefined;
        const file_name = try root.get_config_file_name(@import("gui_config"), &file_name_buffer);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_gui_config_meta: Meta = .{ .description = "Edit gui configuration" };

    pub fn open_tabs_style_config(self: *Self, ctx: Ctx) Result {
        try self.open_style_config(@import("status/tabs.zig").Style, ctx.now);
    }
    pub const open_tabs_style_config_meta: Meta = .{ .description = "Edit tab style" };

    pub fn open_home_style_config(self: *Self, ctx: Ctx) Result {
        try self.open_style_config(@import("home.zig").Style, ctx.now);
    }
    pub const open_home_style_config_meta: Meta = .{ .description = "Edit home screen" };

    pub fn dump_widget_tree(self: *Self, ctx: Ctx) Result {
        var widget_tree: std.Io.Writer.Allocating = .init(self.allocator);
        defer widget_tree.deinit();
        try tui.dump_widget_tree(&widget_tree.writer);
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "widget tree", widget_tree.written(), "text" }));
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const dump_widget_tree_meta: Meta = .{ .description = "Dump widget tree info" };

    pub fn dump_keybinds(self: *Self, ctx: Ctx) Result {
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try write_keybinds(self.allocator, &content.writer, ctx);
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ "keybinds", content.written(), "text" }));
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const dump_keybinds_meta: Meta = .{ .description = "Dump keybindings", .arguments = &.{.string} };

    pub fn get_keybinds(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var content: std.Io.Writer.Allocating = .init(self.allocator);
        defer content.deinit();
        try write_keybinds(self.allocator, &content.writer, ctx);
        try send_lines(reply, std.mem.trimEnd(u8, content.written(), "\n"), 1, std.math.maxInt(usize));
    }
    pub const get_keybinds_meta: Meta = .{ .arguments = &.{.string} };

    fn write_keybinds(allocator: std.mem.Allocator, writer: *std.Io.Writer, ctx: Ctx) !void {
        const keyhints = @import("keyhints.zig");
        var filter: keyhints.Filter = .all;
        if (!(try ctx.args.match(.{}) or try ctx.args.match(.{tp.extract(&filter)})))
            return error.InvalidKeybindsArgument;
        const mode = tui.keyhints_input_mode() orelse return error.NoInputMode;
        try keyhints.write(allocator, writer, mode, filter);
    }

    pub fn get_widget_tree(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var widget_tree: std.Io.Writer.Allocating = .init(self.allocator);
        defer widget_tree.deinit();
        try tui.dump_widget_tree(&widget_tree.writer);
        try send_lines(reply, std.mem.trimEnd(u8, widget_tree.written(), "\n"), 1, std.math.maxInt(usize));
    }
    pub const get_widget_tree_meta: Meta = .{};

    pub fn change_file_type(_: *Self, ctx: Ctx) Result {
        return tui.open_overlay(@import("mode/overlay/file_type_palette.zig").Variant("set_file_type", "Select file type", false).Type, ctx);
    }
    pub const change_file_type_meta: Meta = .{ .description = "Change file type" };

    pub fn open_file_type_config(self: *Self, ctx: Ctx) Result {
        var file_type_name: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&file_type_name)}) catch false))
            return tui.open_overlay(
                @import("mode/overlay/file_type_palette.zig").Variant("open_file_type_config", "Edit file type", true).Type,
                .empty_from(ctx),
            );

        const file_name = try file_type_config.get_config_file_path(self.allocator, file_type_name);
        defer self.allocator.free(file_name);

        const file: ?std.Io.File = std.Io.Dir.openFileAbsolute(root.get_io(), file_name, .{ .mode = .read_only }) catch null;
        if (file) |f| {
            f.close(root.get_io());
            return tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
        }

        const content = try file_type_config.get_default(self.allocator, file_type_name);
        defer self.allocator.free(content);

        tui.reset_drag_context();
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{
            file_name,
            content,
            "conf",
        }));
        if (self.get_active_buffer()) |buffer| self.buffer_manager.mark_not_ephemeral(buffer);
        self.location_update_from_editor();
    }
    pub const open_file_type_config_meta: Meta = .{
        .arguments = &.{.string},
        .description = "Edit file type configuration",
    };

    pub fn open_lsp_config_global(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return no_lsp_error();
        const file_type = editor.file_type orelse return no_lsp_error();
        const language_server = file_type.language_server orelse return no_lsp_error();
        const lsp_name = language_server[0];
        const file_name = try lsp_config.get_config_file_path(null, lsp_name, .global, .mk_parents);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_lsp_config_global_meta: Meta = .{ .description = "Edit LSP configuration (global)" };

    pub fn open_lsp_config_project(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return no_lsp_error();
        const file_type = editor.file_type orelse return no_lsp_error();
        const language_server = file_type.language_server orelse return no_lsp_error();
        const lsp_name = language_server[0];
        const project = tp.env.get().str("project");
        const file_name = try lsp_config.get_config_file_path(project, lsp_name, .project, .mk_parents);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_lsp_config_project_meta: Meta = .{ .description = "Edit LSP configuration (project)" };

    pub fn open_lsp_settings_global(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return no_lsp_error();
        const file_type = editor.file_type orelse return no_lsp_error();
        const language_server = file_type.language_server orelse return no_lsp_error();
        const lsp_name = language_server[0];
        const file_name = try lsp_config.get_settings_file_path(null, lsp_name, .global, .mk_parents);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_lsp_settings_global_meta: Meta = .{ .description = "Edit LSP settings (global)" };

    pub fn open_lsp_settings_project(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return no_lsp_error();
        const file_type = editor.file_type orelse return no_lsp_error();
        const language_server = file_type.language_server orelse return no_lsp_error();
        const lsp_name = language_server[0];
        const project = tp.env.get().str("project");
        const file_name = try lsp_config.get_settings_file_path(project, lsp_name, .project, .mk_parents);
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_lsp_settings_project_meta: Meta = .{ .description = "Edit LSP settings (project)" };

    pub fn open_lsp_log(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return no_lsp_error();
        const file_type = editor.file_type orelse return no_lsp_error();
        const language_server = file_type.language_server orelse return no_lsp_error();
        if (language_server.len == 0) return no_lsp_error();
        const lsp_name = language_server[0];
        const file_name = try lsp_config.get_log_file_path(self.allocator, lsp_name);
        defer self.allocator.free(file_name);
        std.Io.Dir.accessAbsolute(root.get_io(), file_name, .{}) catch {
            const logger = log.logger("editor");
            defer logger.deinit();
            return logger.print("no log file for LSP '{s}'", .{lsp_name});
        };
        try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
    }
    pub const open_lsp_log_meta: Meta = .{ .description = "Language: Open language server log" };

    pub fn cleanup_crash_log(self: *Self, _: Ctx) Result {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try crash.log_file_path(&path_buf);
        std.Io.Dir.deleteFileAbsolute(root.get_io(), path) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        const buffer = self.buffer_manager.get_buffer_for_file(path) orelse return;
        buffer_lsp.close(buffer);
        buffer.ephemeral = .generated;
        try self.buffer_manager.rename_buffer(buffer, "*crash log*");
        _ = self.widgets_widget.msg(.{"splits_updated"}) catch {};
        tui.need_render(@src());
    }
    pub const cleanup_crash_log_meta: Meta = .{};

    pub fn create_scratch_buffer(self: *Self, ctx: Ctx) Result {
        const args = try ctx.args.clone(self.allocator);
        defer self.allocator.free(args.buf);
        tui.reset_drag_context();

        var file_path: []const u8 = undefined;
        if (ctx.args.match(.{ tp.extract(&file_path), tp.string, tp.string }) catch false or
            ctx.args.match(.{ tp.extract(&file_path), tp.string }) catch false or
            ctx.args.match(.{tp.extract(&file_path)}) catch false)
        {
            if (self.buffer_manager.get_buffer_for_file(file_path)) |_| {
                var buf: [tp.max_message_size]u8 = undefined;
                try command.executeName("navigate", try command.fmtbuf(&buf, .{ .file = file_path }));
                tui.need_render(@src());
                self.location_update_from_editor();
                return;
            }
        }

        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", .{ .io = ctx.io, .now = ctx.now, .args = args });
        if (args.buf.len == 0 or (args.match(.{}) catch false)) self.mark_active_buffer_user_created();
        tui.need_render(@src());
        self.location_update_from_editor();
    }
    pub const create_scratch_buffer_meta: Meta = .{ .arguments = &.{ .string, .string, .string } };

    pub fn replace_scratch_buffer(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var content: []const u8 = undefined;
        if (!(try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&content), tp.string }) or
            try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&content) })))
            return error.InvalidReplaceScratchBufferArgument;
        self.leave_maximized_panel();
        const existing = self.buffer_manager.get_buffer_for_file(file_path) != null;
        try create_scratch_buffer(self, ctx);
        if (!existing) return;
        const editor = self.get_active_editor() orelse return;
        const buffer = editor.buffer orelse return;
        var sel: Buffer.Selection = .{};
        sel.end.move_buffer_end(buffer.root, editor.metrics);
        var root_ = try buffer.root.delete_range(sel, buffer.allocator, null, editor.metrics);
        _, _, root_ = try root_.insert_chars(0, 0, content, buffer.allocator, editor.metrics);
        try editor.update_buf(root_, ctx.now);
        editor.clamp(ctx.now);
        editor.forced_mark_clean(.empty_from(ctx)) catch {};
        tui.need_render(@src());
    }
    pub const replace_scratch_buffer_meta: Meta = .{ .arguments = &.{ .string, .string, .string } };

    pub fn create_new_file(self: *Self, ctx: Ctx) Result {
        var name: std.Io.Writer.Allocating = .init(self.allocator);
        defer name.deinit();
        const file_path = try self.unique_buffer_name(&name, .new_file);
        const language = tp.env.get().str("language");
        const file_type = if (language.len > 0) language else tui.config().new_file_default_file_type;
        if (file_type) |file_type_|
            try command.executeName("create_scratch_buffer", command.fmt(.{ file_path, "", file_type_ }))
        else
            try command.executeName("create_scratch_buffer", command.fmt(.{file_path}));
        self.mark_active_buffer_user_created();
        if (file_type == null)
            try command.executeName("change_file_type", .empty_from(ctx));
    }
    pub const create_new_file_meta: Meta = .{ .description = "New file" };

    pub fn create_buffer(self: *Self, ctx: Ctx) Result {
        if (try self.create_buffer_after_navigations(ctx)) return;
        var kind: BufferKind = .scratch;
        var name: ?[]const u8 = null;
        var language: ?[]const u8 = null;
        var visibility: BufferVisibility = .shown;
        if (!try ctx.args.match(.{ tp.extract(&kind), tp.extract(&name), tp.extract(&language), tp.extract(&visibility) }) and
            !try ctx.args.match(.{ tp.extract(&kind), tp.extract(&name), tp.extract(&language) }))
            return error.InvalidCreateBufferArgument;
        if (kind == .new_file and language == null) language = tui.config().new_file_default_file_type;

        tui.reset_drag_context();
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var default_name: std.Io.Writer.Allocating = .init(self.allocator);
        defer default_name.deinit();
        const file_path = if (name) |name_| blk: {
            const file_path = if (kind == .scratch) name_ else project_manager.normalize_file_path(name_, &file_path_buf);
            if (self.buffer_manager.get_buffer_for_file(file_path)) |_| return error.BufferAlreadyOpen;
            break :blk file_path;
        } else try self.unique_buffer_name(&default_name, kind);

        const buffer = switch (visibility) {
            .shown => blk: {
                try self.create_editor(ctx.now);
                try command.executeName("open_scratch_buffer", if (language) |lang|
                    command.fmt(.{ file_path, "", lang })
                else
                    command.fmt(.{ file_path, "" }));
                const editor = self.get_active_editor() orelse return error.Stop;
                break :blk editor.buffer orelse return error.Stop;
            },
            .hidden => blk: {
                const buffer = try self.buffer_manager.create_hidden(file_path, ctx.now);
                const file_type = if (language) |lang| try file_type_config.get(lang) else file_type_config.guess_file_type(file_path, "");
                buffer.file_type_name = if (file_type) |ft| ft.name else file_type_config.default.name;
                buffer.file_type_icon = if (file_type) |ft| ft.icon orelse file_type_config.default.icon else file_type_config.default.icon;
                buffer.file_type_color = if (file_type) |ft| ft.color orelse file_type_config.default.color else file_type_config.default.color;
                break :blk buffer;
            },
        };
        if (name != null and kind != .scratch) {
            buffer.file_exists = if (std.Io.Dir.cwd().access(ctx.io, file_path, .{})) |_| true else |_| false;
            self.buffer_manager.mark_not_ephemeral(buffer);
        } else {
            self.buffer_manager.mark_user_created(buffer);
        }
        buffer.mark_dirty();
        if (visibility == .shown) {
            tui.need_render(@src());
            self.location_update_from_editor();
        }
        if (ctx.reply) |reply| {
            try self.buffer_manager.add_listener(buffer, .{ .id = reply.id, .track = .full, .target = .{ .process = reply.piid } });
            try reply.send(.{ "buffer", buffer.to_ref() }).check();
        }
        if (kind == .new_file and language == null and visibility == .shown)
            try command.executeName("change_file_type", .empty_from(ctx));
    }
    pub const create_buffer_meta: Meta = .{ .arguments = &.{ .string, .string, .string, .string } };

    pub fn save_buffer(self: *Self, ctx: Ctx) Result {
        var auto_save: bool = false;
        var file_path: []const u8 = undefined;
        if (ctx.args.match(.{ tp.extract(&file_path), "auto_save" }) catch false) {
            auto_save = true;
        } else if (!(ctx.args.match(.{tp.extract(&file_path)}) catch false))
            return error.InvalidSaveBufferArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);

        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;

        if (self.get_editor_for_file(file_path)) |editor| blk: {
            const editor_buffer = editor.buffer orelse break :blk;
            if (buffer == editor_buffer) {
                try editor.save_file(.empty_from(ctx));
                return;
            }
        }

        const logger = log.logger("buffer");
        defer logger.deinit();
        if (buffer.is_ephemeral()) return logger.print_err("save", "ephemeral buffer, use save as", .{});
        if (!buffer.is_dirty()) {
            if (!auto_save) logger.print("no changes to save", .{});
            return;
        }
        self.buffer_manager.save(buffer, .{ .auto_save = auto_save }) catch |e| switch (e) {
            error.FileChangedOnDisk => return logger.print_err("save", "{s} changed on disk, use force_save_file to overwrite", .{buffer.get_file_path()}),
            else => return tp.exit_error(e, @errorReturnTrace()),
        };
    }
    pub const save_buffer_meta: Meta = .{ .arguments = &.{.string} };

    pub fn buffer_saved(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var auto_save = false;
        if (!(ctx.args.match(.{ tp.extract(&file_path), tp.extract(&auto_save) }) catch false))
            return error.InvalidBufferSavedArgument;
        if (self.get_editor_for_file(file_path)) |editor| editor.buffer_saved(file_path, auto_save);
    }
    pub const buffer_saved_meta: Meta = .{};

    pub fn save_file_as(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&file_path)}) catch false))
            return error.InvalidSaveFileAsArgument;

        if (self.get_active_editor()) |editor| {
            const buffer = editor.buffer orelse return;
            const content = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
            const now = root.get_now();
            const primary = editor.get_primary().*;

            var existing = false;
            if (self.buffer_manager.get_buffer_for_file(file_path)) |new_buffer| {
                if (buffer == new_buffer)
                    return tp.exit("same file");
                if (new_buffer.is_dirty())
                    return tp.exit("save as would overwrite unsaved changes");
                existing = true;
                if (self.get_editor_for_buffer(new_buffer)) |other_editor|
                    other_editor.close_editor() catch {};
            }
            try self.create_editor(ctx.now);
            const file_type = if (buffer.file_type_name) |name|
                if (std.mem.eql(u8, name, file_type_config.default.name)) null else name
            else
                null;
            try command.executeName("open_scratch_buffer", if (file_type) |name|
                command.fmt(.{ file_path, "", name })
            else
                command.fmt(.{ file_path, "" }));
            if (self.get_active_editor()) |new_editor| {
                const new_buffer = new_editor.buffer orelse return;
                if (existing) new_editor.update_buf(new_buffer.root, now) catch {}; // store an undo point
                try new_buffer.reset_from_string_and_update(content, now);
                self.buffer_manager.mark_not_ephemeral(new_buffer);
                new_buffer.mark_dirty();
                new_editor.get_primary().* = primary;
                new_editor.clamp(ctx.now);
                new_editor.update_buf(new_buffer.root, now) catch {};
                tui.need_render(@src());
            }
            try command.executeName("save_file", .empty_from(ctx));
            try command.executeName("place_next_tab", .fmt(.{
                if (buffer.is_ephemeral()) "before" else "after",
                buffer.to_ref(),
            }));
            if (buffer.is_ephemeral()) {
                buffer_lsp.close(buffer);
                self.buffer_manager.close_buffer(buffer);
            }
        }
        self.location_update_from_editor();
    }
    pub const save_file_as_meta: Meta = .{ .arguments = &.{.string} };

    pub fn delete_file(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return tp.exit("no file");
        const buffer = editor.buffer orelse return tp.exit("no file");
        if (buffer.is_ephemeral()) return tp.exit("not a file");
        try apply_single_file_operation(self.allocator, .{ .kind = .delete, .path = buffer.get_file_path(), .conflict = .overwrite }, .{});
    }
    pub const delete_file_meta: Meta = .{ .description = "Delete file" };

    pub fn delete_buffer(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&file_path)}) catch false)) {
            const editor = self.get_active_editor() orelse return error.InvalidDeleteBufferArgument;
            file_path = editor.file_path orelse return error.InvalidDeleteBufferArgument;
        }
        const logger = log.logger("buffer");
        defer logger.deinit();
        const buffer = self.find_buffer(file_path) orelse
            return logger.print_err("delete_buffer", "no buffer for {s}", .{file_path});
        if (buffer.file_state == .deleted_on_disk)
            return self.confirm_close_deleted_buffers(&.{buffer}, .save_and_delete);
        if (buffer.is_dirty())
            return tp.exit("unsaved changes");
        if (self.get_editor_for_buffer(buffer)) |editor|
            editor.close_file(.empty_from(ctx)) catch |e| return e;
        buffer_lsp.close(buffer);
        self.buffer_manager.delete_buffer(buffer);
        logger.print("deleted buffer {s}", .{file_path});
        tui.need_render(@src());
    }
    pub const delete_buffer_meta: Meta = .{ .arguments = &.{.string} };

    pub fn close_buffer(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&file_path)}) catch false))
            return error.InvalidDeleteBufferArgument;
        const buffer = self.find_buffer(file_path) orelse return;
        if (buffer.file_state == .deleted_on_disk)
            return self.confirm_close_deleted_buffers(&.{buffer}, .save_and_close);
        if (buffer.is_dirty())
            return tp.exit("unsaved changes");
        if (self.get_editor_for_buffer(buffer)) |editor| {
            editor.close_file(.empty_from(ctx)) catch |e| return e;
            return;
        }
        buffer_lsp.close(buffer);
        _ = self.buffer_manager.close_buffer(buffer);
        tui.need_render(@src());
    }
    pub const close_buffer_meta: Meta = .{ .arguments = &.{.string} };

    pub fn close_deleted_buffers(self: *Self, ctx: Ctx) Result {
        var action: DeletedBufferAction = undefined;
        var paths: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&action), tp.extract_cbor(&paths) }))
            return error.InvalidCloseDeletedBuffersArgument;
        var len = try cbor.decodeArrayHeader(&paths);
        while (len > 0) : (len -= 1) {
            var file_path: []const u8 = undefined;
            if (!try cbor.matchString(&paths, &file_path))
                return error.InvalidCloseDeletedBuffersArgument;
            const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse continue;
            switch (action) {
                .discard => try self.discard_buffer(buffer),
                .save_and_close => try self.save_buffer_then(buffer, "close_buffer"),
                .save_and_delete => try self.save_buffer_then(buffer, "delete_buffer"),
            }
        }
        tui.need_render(@src());
    }
    pub const close_deleted_buffers_meta: Meta = .{ .arguments = &.{ .string, .array } };

    pub fn restore_session(self: *Self, _: Ctx) Result {
        const logger = log.logger("session");
        defer logger.deinit();
        const file_name = tp.env.get().str("restore-session-file");
        if (file_name.len == 0) return;
        const remove_session = tp.env.get().is("remove-session-file");
        defer if (remove_session) std.Io.Dir.deleteFileAbsolute(root.get_io(), file_name) catch {};
        const color_scheme: tui.RestoreColorScheme = if (remove_session) .restore else .skip;
        self.read_restore_info(root.get_io(), root.get_now(), file_name, color_scheme) catch |e|
            return discard_restore_info(logger, file_name, e);
        logger.print("session restored", .{});
        tui.need_render(@src());
    }
    pub const restore_session_meta: Meta = .{};

    pub fn toggle_panel(self: *Self, ctx: Ctx) Result {
        if (self.bottom_area.visible()) {
            self.bottom_area.hide();
        } else if (!self.bottom_area.empty()) {
            self.bottom_area.show();
            self.bottom_area.focus_active();
        } else try open_terminal(self, .empty_from(ctx));
    }
    pub const toggle_panel_meta: Meta = .{ .description = "Toggle panel" };

    pub fn toggle_maximize_panel(self: *Self, _: Ctx) Result {
        self.bottom_area.toggle_maximize();
        if (self.bottom_area.visible() and !self.bottom_area.is_maximized())
            if (self.current_terminal()) |vt| if (self.is_panel_view_showing(terminal_view)) vt.unfocus();
    }
    pub const toggle_maximize_panel_meta: Meta = .{
        .description = "Toggle maximize panel",
        .icon = "",
    };

    pub fn toggle_fullwindow_panel(self: *Self, _: Ctx) Result {
        self.bottom_area.toggle_full_window();
        if (self.bottom_area.visible() and !self.bottom_area.is_maximized())
            if (self.current_terminal()) |vt| if (self.is_panel_view_showing(terminal_view)) vt.unfocus();
    }
    pub const toggle_fullwindow_panel_meta: Meta = .{
        .description = "Toggle full window panel",
        .icon = "",
    };

    pub fn unset_fullwindow_panel(self: *Self, _: Ctx) Result {
        self.bottom_area.unset_full_window();
    }
    pub const unset_fullwindow_panel_meta: Meta = .{};

    pub fn toggle_top_bar(self: *Self, _: Ctx) Result {
        self.top_bar_hidden = !self.top_bar_hidden;
        self.update_bars_visibility();
        tui.resize();
    }
    pub const toggle_top_bar_meta: Meta = .{ .description = "Toggle tab bar" };

    pub fn toggle_bottom_bar(self: *Self, _: Ctx) Result {
        self.bottom_bar_hidden = !self.bottom_bar_hidden;
        self.update_bars_visibility();
        tui.resize();
    }
    pub const toggle_bottom_bar_meta: Meta = .{ .description = "Toggle status bar" };

    pub fn grow_panel(self: *Self, ctx: Ctx) Result {
        var n: usize = 1;
        _ = try ctx.args.match(.{tp.extract(&n)});
        self.bottom_area.set_height_rel(@intCast(n));
    }
    pub const grow_panel_meta: Meta = .{ .description = "Make the panel larger" };

    pub fn shrink_panel(self: *Self, ctx: Ctx) Result {
        var n: usize = 1;
        _ = try ctx.args.match(.{tp.extract(&n)});
        const neg_n = 0 - @as(isize, @intCast(n));
        self.bottom_area.set_height_rel(neg_n);
    }
    pub const shrink_panel_meta: Meta = .{ .description = "Make the panel smaller" };

    pub fn panel_tab_next(self: *Self, _: Ctx) Result {
        self.bottom_area.cycle_tab(.next);
    }
    pub const panel_tab_next_meta: Meta = .{ .description = "Switch to next panel tab" };

    pub fn panel_tab_prev(self: *Self, _: Ctx) Result {
        self.bottom_area.cycle_tab(.previous);
    }
    pub const panel_tab_prev_meta: Meta = .{ .description = "Switch to previous panel tab" };

    pub fn panel_tab_move_next(self: *Self, _: Ctx) Result {
        try self.bottom_area.move_active_tab(.next);
    }
    pub const panel_tab_move_next_meta: Meta = .{ .description = "Move panel tab to next position" };

    pub fn panel_tab_move_prev(self: *Self, _: Ctx) Result {
        try self.bottom_area.move_active_tab(.previous);
    }
    pub const panel_tab_move_prev_meta: Meta = .{ .description = "Move panel tab to previous position" };

    pub fn panel_tab_close(self: *Self, ctx: Ctx) Result {
        var id: Panel.Id = 0;
        if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&id)}))
            self.bottom_area.close(id)
        else
            self.bottom_area.close_active();
    }
    pub const panel_tab_close_meta: Meta = .{ .description = "Close tab", .arguments = &.{.integer} };

    pub fn panel_unfocus(self: *Self, _: Ctx) Result {
        if (self.bottom_area.is_maximized()) return;
        if (self.focused_panel()) |_| tui.clear_keyboard_focus();
    }
    pub const panel_unfocus_meta: Meta = .{ .description = "Return focus" };

    pub fn panel_scroll_up(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.line_up);
    }
    pub const panel_scroll_up_meta: Meta = .{ .description = "Scroll up" };

    pub fn panel_scroll_down(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.line_down);
    }
    pub const panel_scroll_down_meta: Meta = .{ .description = "Scroll down" };

    pub fn panel_scroll_left(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.left);
    }
    pub const panel_scroll_left_meta: Meta = .{ .description = "Scroll left" };

    pub fn panel_scroll_right(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.right);
    }
    pub const panel_scroll_right_meta: Meta = .{ .description = "Scroll right" };

    pub fn panel_scroll_line_start(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.line_start);
    }
    pub const panel_scroll_line_start_meta: Meta = .{ .description = "Scroll to the start" };

    pub fn panel_scroll_line_end(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.line_end);
    }
    pub const panel_scroll_line_end_meta: Meta = .{ .description = "Scroll to the end" };

    pub fn panel_scroll_page_up(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.page_up);
    }
    pub const panel_scroll_page_up_meta: Meta = .{ .description = "Scroll up a page" };

    pub fn panel_scroll_half_page_up(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.half_page_up);
    }
    pub const panel_scroll_half_page_up_meta: Meta = .{ .description = "Scroll up half a page" };

    pub fn panel_scroll_half_page_down(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.half_page_down);
    }
    pub const panel_scroll_half_page_down_meta: Meta = .{ .description = "Scroll down half a page" };

    pub fn panel_scroll_page_down(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.page_down);
    }
    pub const panel_scroll_page_down_meta: Meta = .{ .description = "Scroll down a page" };

    pub fn panel_toggle_centered_view(_: *Self, _: Ctx) Result {
        const conf = tui.config_mut();
        conf.panel_centered_view = !conf.panel_centered_view;
        try tui.save_config();
        tui.resize();
    }
    pub const panel_toggle_centered_view_meta: Meta = .{ .description = "Toggle centered panel view" };

    pub fn panel_expand_centered_view(_: *Self, _: Ctx) Result {
        const conf = tui.config_mut();
        conf.panel_centered_view_width += 2;
        try tui.save_config();
        tui.resize();
    }
    pub const panel_expand_centered_view_meta: Meta = .{ .description = "Expand centered panel view" };

    pub fn panel_shrink_centered_view(_: *Self, _: Ctx) Result {
        const conf = tui.config_mut();
        conf.panel_centered_view_width = @max(2, conf.panel_centered_view_width -| 2);
        try tui.save_config();
        tui.resize();
    }
    pub const panel_shrink_centered_view_meta: Meta = .{ .description = "Shrink centered panel view" };

    pub fn panel_reset_centered_view(_: *Self, _: Ctx) Result {
        const conf = tui.config_mut();
        conf.panel_centered_view_width = (@import("config"){}).panel_centered_view_width;
        try tui.save_config();
        tui.resize();
    }
    pub const panel_reset_centered_view_meta: Meta = .{ .description = "Reset centered panel view width" };

    pub fn panel_scroll_top(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.top);
    }
    pub const panel_scroll_top_meta: Meta = .{ .description = "Scroll to the top" };

    pub fn panel_scroll_bottom(self: *Self, _: Ctx) Result {
        self.scroll_focused_panel(.bottom);
    }
    pub const panel_scroll_bottom_meta: Meta = .{ .description = "Scroll to the bottom" };

    pub fn panel_copy(self: *Self, _: Ctx) Result {
        if (self.focused_panel()) |p| p.copy();
    }
    pub const panel_copy_meta: Meta = .{ .description = "Copy all" };

    pub fn panel_clear(self: *Self, _: Ctx) Result {
        if (self.focused_panel()) |p| p.clear();
    }
    pub const panel_clear_meta: Meta = .{ .description = "Clear" };

    pub fn panel_split(self: *Self, _: Ctx) Result {
        try self.bottom_area.split();
    }
    pub const panel_split_meta: Meta = .{ .description = "Move to new group" };

    pub fn panel_move_tab_left(self: *Self, _: Ctx) Result {
        try self.bottom_area.move_active(.left);
    }
    pub const panel_move_tab_left_meta: Meta = .{ .description = "Move left" };

    pub fn panel_move_tab_right(self: *Self, _: Ctx) Result {
        try self.bottom_area.move_active(.right);
    }
    pub const panel_move_tab_right_meta: Meta = .{ .description = "Move right" };

    pub fn panel_focus_next_group(self: *Self, _: Ctx) Result {
        self.bottom_area.focus_group(.right);
    }
    pub const panel_focus_next_group_meta: Meta = .{ .description = "Focus next group" };

    pub fn panel_focus_prev_group(self: *Self, _: Ctx) Result {
        self.bottom_area.focus_group(.left);
    }
    pub const panel_focus_prev_group_meta: Meta = .{ .description = "Focus previous group" };

    pub fn restore_panel_layout(self: *Self, _: Ctx) Result {
        const state = self.panel_layout_state orelse return;
        defer {
            self.allocator.free(state);
            self.panel_layout_state = null;
        }
        try self.bottom_area.restore_state(state, panel_registry.restore);
    }
    pub const restore_panel_layout_meta: Meta = .{};

    pub fn toggle_logview(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(logview, .toggle);
    }
    pub const toggle_logview_meta: Meta = .{};

    pub fn show_logview(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(logview, .enable);
    }
    pub const show_logview_meta: Meta = .{ .description = "View log" };

    pub fn toggle_inputview(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(input_view, .toggle);
    }
    pub const toggle_inputview_meta: Meta = .{ .description = "Toggle raw input log" };

    pub fn toggle_keybindview(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(keybind_view, .toggle);
    }
    pub const toggle_keybindview_meta: Meta = .{ .description = "Toggle keybind log" };

    pub fn toggle_inspector_view(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(@import("inspector_view.zig"), .toggle);
    }
    pub const toggle_inspector_view_meta: Meta = .{ .description = "Toggle inspector view" };

    pub fn show_inspector_view(self: *Self, _: Ctx) Result {
        try self.toggle_focusable_panel_view(@import("inspector_view.zig"), .enable);
    }
    pub const show_inspector_view_meta: Meta = .{};

    pub fn toggle_terminal_view(self: *Self, _: Ctx) Result {
        if (self.is_panel_view_showing(terminal_view))
            self.bottom_area.hide()
        else
            _ = try self.show_current_terminal();
    }
    pub const toggle_terminal_view_meta: Meta = .{ .description = "Toggle terminal" };

    pub fn show_filelist(self: *Self, _: Ctx) Result {
        const fl = try self.show_filelist() orelse return;
        if (self.bottom_area.is_maximized()) fl.focus();
    }
    pub const show_filelist_meta: Meta = .{ .description = "Show the file list" };

    pub fn hide_filelist(self: *Self, _: Ctx) Result {
        self.hide_filelist();
    }
    pub const hide_filelist_meta: Meta = .{ .description = "Hide the file list" };

    pub fn focus_panel(self: *Self, _: Ctx) Result {
        if (self.bottom_area.empty()) return;
        self.bottom_area.show();
        self.bottom_area.focus_active();
    }
    pub const focus_panel_meta: Meta = .{ .description = "Focus the panel" };

    pub fn focus_filelist(self: *Self, _: Ctx) Result {
        if (self.bottom_area.current_of(filelist_view)) |cur| if (cur.panel_input.focused) {
            if (!self.bottom_area.is_maximized()) cur.unfocus();
            return;
        };
        const fl = try self.show_filelist() orelse return;
        fl.focus();
    }
    pub const focus_filelist_meta: Meta = .{ .description = "Focus the file list" };

    pub fn restore_filelist_tabs(self: *Self, ctx: Ctx) Result {
        var show: bool = false;
        _ = try ctx.args.match(.{tp.extract(&show)});
        _ = try self.open_filelist_panels(.{ .show = show });
    }
    pub const restore_filelist_tabs_meta: Meta = .{ .arguments = &.{.boolean} };

    pub fn open_terminal(self: *Self, ctx: Ctx) Result {
        const have_args = ctx.args.buf.len > 0 and try ctx.args.match(.{ tp.string, tp.more });

        if (!have_args) if (self.current_terminal()) |tv| {
            std.log.debug("open_terminal: toggle_focus", .{});
            if (self.is_panel_view_showing(terminal_view) and self.terminal_panel(tv.vt) != null) {
                const f = self.terminal_panel(tv.vt).?;
                if (f.group.is_active(f.panel.id)) {
                    tv.toggle_focus();
                    return;
                }
            }
            _ = try self.open_terminal_panel(tv.vt, .{ .focus = true });
            return;
        };

        var buf: [tp.max_message_size]u8 = undefined;
        if (ctx.args.buf.len > 0)
            std.log.debug("open_terminal: {s}", .{ctx.args.to_json(&buf) catch "(error)"});
        _ = try self.run_in_terminal(ctx);
    }
    pub const open_terminal_meta: Meta = .{ .description = "Open terminal" };

    pub fn terminal_new(self: *Self, ctx: Ctx) Result {
        if (!conpty_downloader.allow_new_terminal()) return;
        var profile_name: []const u8 = "";
        var target: PanelArea.Target = .focused_group;
        const have_name = (ctx.args.match(.{tp.extract(&profile_name)}) catch false) or
            (ctx.args.match(.{ tp.extract(&profile_name), tp.extract(&target) }) catch false);

        var maximize: ?Vt.Profile.Maximize = null;
        const vt = if (have_name and profile_name.len > 0) blk: {
            if (try Vt.find_profile(self.allocator, profile_name)) |found| {
                var profile = found;
                defer profile.deinit(self.allocator);
                maximize = profile.maximize;
                break :blk try Vt.run_new_profile(root.get_io(), self.allocator, profile, 24, 80);
            }
            std.log.err("terminal_new: unknown profile '{s}'", .{profile_name});
            return error.Stop;
        } else try Vt.run_new_cmd(root.get_io(), self.allocator, .empty(), 24, 80);

        _ = try self.open_terminal_panel(vt, .{ .focus = true, .target = target });
        if (maximize) |maximize_| self.bottom_area.set_maximized(maximize_ == .always);
    }
    pub const terminal_new_meta: Meta = .{
        .description = "Open a new terminal",
        .arguments = &.{.string},
        .icon = "",
    };

    pub fn open_terminal_profile(self: *Self, ctx: Ctx) Result {
        var name: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&name)})) return error.InvalidOpenTerminalProfileArgument;
        const file_name = Vt.Profile.file_path_for_name(self.allocator, name) catch |e| return tp.exit_error(e, @errorReturnTrace());
        defer self.allocator.free(file_name);
        self.leave_maximized_panel();
        tui.clear_keyboard_focus();

        if (root.is_file(file_name)) {
            try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_name } });
            return;
        }

        if (try Vt.find_profile(self.allocator, name)) |found| {
            var profile = found;
            defer profile.deinit(self.allocator);
            return self.open_profile_buffer(ctx.now, file_name, profile);
        }
        return self.open_profile_buffer(ctx.now, file_name, .{ .name = name });
    }
    pub const open_terminal_profile_meta: Meta = .{ .description = "Add or edit terminal profile", .arguments = &.{.string} };

    pub fn terminal_next_vt(self: *Self, _: Ctx) Result {
        try self.switch_terminal_vt(.next);
    }
    pub const terminal_next_vt_meta: Meta = .{ .description = "Switch to next terminal" };

    pub fn terminal_previous_vt(self: *Self, _: Ctx) Result {
        try self.switch_terminal_vt(.previous);
    }
    pub const terminal_previous_vt_meta: Meta = .{ .description = "Switch to previous terminal" };

    pub fn terminal_select(self: *Self, ctx: Ctx) Result {
        var idx: usize = undefined;
        var target: PanelArea.Target = .focused_group;
        if (!(try ctx.args.match(.{tp.extract(&idx)}) or
            try ctx.args.match(.{ tp.extract(&idx), tp.extract(&target) })))
            return error.InvalidTerminalSelectArgument;
        const vt = Vt.Manager.by_index(idx) orelse return;
        _ = try self.open_terminal_panel(vt, .{ .focus = true, .target = target });
    }
    pub const terminal_select_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn send_to_terminal(self: *Self, ctx: Ctx) Result {
        var text: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&text)}))
            return;

        const tv = try self.show_current_terminal() orelse return;
        if (tui.config().terminal_focus_after_send)
            tv.focus();
        tv.send_text(text);
        tui.need_render(@src());
    }
    pub const send_to_terminal_meta: Meta = .{ .arguments = &.{.string} };

    pub fn unfocus_terminal(self: *Self, _: Ctx) Result {
        if (self.current_terminal()) |tv| {
            if (tv.panel_input.focused and self.bottom_area.is_maximized()) return;
            tv.toggle_focus();
        }
    }
    pub const unfocus_terminal_meta: Meta = .{ .description = "Unfocus terminal" };

    pub fn get_terminal_state(self: *Self, ctx: Ctx) Result {
        var id: u64 = 0;
        if (!try ctx.args.match(.{tp.extract(&id)})) return error.InvalidTerminalStateArgument;
        const reply = ctx.reply orelse return;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        const focus: enum { focused, unfocused } = if (self.terminal_view_of(vt)) |tv|
            if (tv.panel_input.focused) .focused else .unfocused
        else
            .unfocused;
        const panel: enum { maximized, normal } = if (self.bottom_area.is_maximized()) .maximized else .normal;
        try reply.send(.{ "terminal_state", focus, panel }).check();
    }
    pub const get_terminal_state_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn get_terminals(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        for (Vt.Manager.all()) |vt| {
            const visibility: Panel.Visibility = if (self.is_terminal_visible(vt)) .visible else .hidden;
            const focus: enum { focused, unfocused } = if (self.terminal_view_of(vt)) |tv|
                if (tv.panel_input.focused) .focused else .unfocused
            else
                .unfocused;
            const status = vt.status.root();
            try reply.send(.{
                "terminal",
                vt.id,
                vt.get_title(),
                vt.vt.cmd.argv,
                vt.cwd.items,
                vt.get_state(visibility),
                visibility,
                focus,
                if (status) |r| r.state else null,
                if (status) |r| r.kind else null,
                if (status) |r| r.progress else null,
                if (status) |r| vt.status.effective_app(r) else "",
                vt.session.items,
            }).check();
        }
    }
    pub const get_terminals_meta: Meta = .{};

    /// ["status", terminal_id, record_id, state, kind, progress, app, title, msg] for each OSC 7501 record
    /// of one terminal or of all terminals, root record first
    pub fn get_terminal_status(_: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: u64 = 0;
        if (try ctx.args.match(.{tp.extract(&id)})) {
            const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
            return vt.send_all_status(reply);
        }
        if (!try ctx.args.match(.{})) return error.InvalidGetTerminalStatusArgument;
        for (Vt.Manager.all()) |vt| try vt.send_all_status(reply);
    }
    pub const get_terminal_status_meta: Meta = .{ .arguments = &.{.integer} };

    /// the records of a terminal like get_terminal_status
    /// the subscription continues until the client disconnects
    pub fn follow_terminal_status(_: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: u64 = 0;
        if (!try ctx.args.match(.{tp.extract(&id)})) return error.InvalidFollowTerminalStatusArgument;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        try vt.follow_status(reply);
    }
    pub const follow_terminal_status_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn set_terminal_session(_: *Self, ctx: Ctx) Result {
        var id: u64 = 0;
        var session: []const u8 = "";
        if (!try ctx.args.match(.{ tp.extract(&id), tp.extract(&session) })) return error.InvalidSetTerminalSessionArgument;
        if (session.len > max_terminal_session) return error.TerminalSessionTooLong;
        for (session) |c| if (c < 0x20 or c == 0x7f) return error.InvalidTerminalSession;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        try vt.set_session(session);
    }
    pub const set_terminal_session_meta: Meta = .{ .arguments = &.{ .integer, .string } };

    /// ["line", number, text] for each line of scrollback of a terminal (unwrapped)
    /// long lines (more than max_text_reply) are chunked with the same number
    pub fn get_terminal_text(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: u64 = 0;
        var first: usize = 1;
        var last: usize = std.math.maxInt(usize);
        if (!(try ctx.args.match(.{tp.extract(&id)}) or
            try ctx.args.match(.{ tp.extract(&id), tp.extract(&first), tp.extract(&last) })))
            return error.InvalidGetTerminalTextArgument;
        if (first < 1) return error.InvalidGetTerminalTextArgument;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try vt.extract_text(self.allocator, &text);
        try send_lines(reply, text.items, first, last);
    }
    pub const get_terminal_text_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer } };

    /// ["command_output", exit_code, state] for the last command of a terminal (from shell marks)
    /// then ["line", number, text] for each line of its output
    /// long lines (more than max_text_reply) are chunked with the same number
    pub fn get_terminal_output(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: u64 = 0;
        if (!try ctx.args.match(.{tp.extract(&id)})) return error.InvalidGetTerminalOutputArgument;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        const range = try vt.extract_last_command_output(self.allocator, &text) orelse return;
        try reply.send(.{ "command_output", range.exit_code, range.state }).check();
        const output = std.mem.trimEnd(u8, text.items, "\n");
        if (output.len > 0) try send_lines(reply, output, 1, std.math.maxInt(usize));
    }
    pub const get_terminal_output_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn get_focus(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        const mode = if (tui.input_mode()) |m| m.mode else "";
        if (tui.mini_mode() != null)
            return reply.send(.{ "focus", "mini_mode", mode, null, mode }).check();
        if (tui.input_mode_outer() != null)
            return reply.send(.{ "focus", "overlay", mode, null, mode }).check();
        if (self.focused_panel()) |panel| {
            const panel_mode = if (panel.mode()) |m| m.mode else mode;
            const id: ?u64 = if (panel.cast(terminal_view)) |tv| tv.vt.id else null;
            return reply.send(.{ "focus", "panel", panel.tag(), id, panel_mode }).check();
        }
        if (self.get_active_editor()) |editor| {
            const buffer = editor.buffer orelse return reply.send(.{ "focus", "editor", null, null, mode }).check();
            return reply.send(.{ "focus", "editor", buffer.get_file_path(), buffer.id, mode }).check();
        }
        return reply.send(.{ "focus", "home", null, null, mode }).check();
    }
    pub const get_focus_meta: Meta = .{};

    pub fn get_buffers(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        const buffers = try self.buffer_manager.list_most_recently_used(self.allocator);
        defer self.allocator.free(buffers);
        for (buffers) |buffer| try reply.send(.{
            "buffer",
            buffer.id,
            buffer.get_file_path(),
            buffer.is_dirty(),
            buffer.is_hidden(),
            buffer.ephemeral,
            buffer.file_type_name,
            buffer.root.lines(),
        }).check();
    }
    pub const get_buffers_meta: Meta = .{};

    pub fn get_editors(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        for (0..self.get_view_count()) |n| {
            const editor = self.get_editor_for_view(n) orelse continue;
            var cursors: std.Io.Writer.Allocating = .init(self.allocator);
            defer cursors.deinit();
            try write_cursors(&cursors.writer, editor);
            try reply.send(.{
                "editor",
                if (editor.buffer) |buffer| buffer.id else null,
                n,
                n == self.active_view,
                cbor.Raw{ .bytes = cursors.written() },
            }).check();
        }
    }
    pub const get_editors_meta: Meta = .{};

    /// ["editor", BUFID, view_index, event] for every event of every editor, for example
    /// ["E", "pos", lines, row, col] or ["E", "sel", begin_row, begin_col, end_row, end_col, "chars", chars]
    /// or ["E", "sel", begin_row, begin_col, end_row, end_col, "lines", lines]
    /// rows and columns in events are 0-based, columns are screen columns
    /// the subscription continues until the client disconnects
    pub fn follow_editors(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        if (!try ctx.args.match(.{})) return error.InvalidFollowEditorsArgument;
        try self.editor_followers.append(self.allocator, reply);
    }
    pub const follow_editors_meta: Meta = .{};

    /// ["filelist", id, kind, label, count, selected] for each file list
    /// selected is a 0-based index or null
    pub fn get_filelists(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        if (!try ctx.args.match(.{})) return error.InvalidGetFilelistsArgument;
        for (self.filelists.lists.items) |fl|
            try reply.send(.{ "filelist", fl.list_id, @tagName(fl.kind), fl.label, fl.len(), fl.selected }).check();
    }
    pub const get_filelists_meta: Meta = .{};

    /// ["item", index, path, begin_line, begin_col, end_line, end_col, severity, text] for each entry
    /// index is 0-based, FIRST and LAST are indexes and LAST is included
    /// lines and columns are 1-based, columns are bytes and end_col is exclusive
    /// text longer than max_text_reply is cut
    pub fn get_filelist(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var list_id: FileList.Id = undefined;
        var first: usize = 0;
        var last: usize = std.math.maxInt(usize);
        if (!(try ctx.args.match(.{tp.extract(&list_id)}) or
            try ctx.args.match(.{ tp.extract(&list_id), tp.extract(&first), tp.extract(&last) })))
            return error.InvalidGetFilelistArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        for (fl.entries.items, 0..) |*entry, idx| {
            if (idx < first) continue;
            if (idx > last) break;
            try send_filelist_item(reply, idx, entry).check();
        }
    }
    pub const get_filelist_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer } };

    /// the "item" reply of get_filelist for one entry
    pub fn get_filelist_item(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var list_id: FileList.Id = undefined;
        var idx: usize = undefined;
        if (!try ctx.args.match(.{ tp.extract(&list_id), tp.extract(&idx) }))
            return error.InvalidGetFilelistItemArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        if (idx >= fl.entries.items.len) return error.FileListItemNotFound;
        try send_filelist_item(reply, idx, &fl.entries.items[idx]).check();
    }
    pub const get_filelist_item_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn set_filelist_item(self: *Self, ctx: Ctx) Result {
        var list_id: FileList.Id = undefined;
        var idx: usize = undefined;
        var path: []const u8 = undefined;
        var begin_line: usize = undefined;
        var begin_col: usize = undefined;
        var end_line: usize = undefined;
        var end_col: usize = undefined;
        var severity: ed.Diagnostic.Severity = undefined;
        var text: []const u8 = undefined;
        if (!try ctx.args.match(.{
            tp.extract(&list_id),
            tp.extract(&idx),
            tp.extract(&path),
            tp.extract(&begin_line),
            tp.extract(&begin_col),
            tp.extract(&end_line),
            tp.extract(&end_col),
            tp.extract(&severity),
            tp.extract(&text),
        })) return error.InvalidSetFilelistItemArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        try fl.set(idx, .{
            .path = project_manager.normalize_file_path(path, &path_buf),
            .begin_line = begin_line -| 1,
            .begin_pos = begin_col -| 1,
            .end_line = end_line -| 1,
            .end_pos = end_col -| 1,
            .lines = text,
            .severity = severity,
            .pos_type = .byte,
        });
        self.filelist_changed(list_id);
    }
    pub const set_filelist_item_meta: Meta = .{ .arguments = &.{ .integer, .integer, .string, .integer, .integer, .integer, .integer, .string, .string } };

    pub fn delete_filelist_item(self: *Self, ctx: Ctx) Result {
        var list_id: FileList.Id = undefined;
        var idx: usize = undefined;
        if (!try ctx.args.match(.{ tp.extract(&list_id), tp.extract(&idx) }))
            return error.InvalidDeleteFilelistItemArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        try fl.delete(idx);
        if (fl.is_empty()) return self.close_filelist_by_id(list_id);
        self.filelist_changed(list_id);
    }
    pub const delete_filelist_item_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn select_filelist_item(self: *Self, ctx: Ctx) Result {
        var list_id: FileList.Id = undefined;
        var idx: usize = undefined;
        if (!try ctx.args.match(.{ tp.extract(&list_id), tp.extract(&idx) }))
            return error.InvalidSelectFilelistItemArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        if (idx >= fl.entries.items.len) return error.FileListItemNotFound;
        const flv = try self.open_filelist_panel(list_id, .{});
        flv.select_and_activate(idx);
    }
    pub const select_filelist_item_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    /// ["filelist", id, "selected", index] when the selection changes
    /// index is 0-based or null, the first reply gives the current selection
    /// ["filelist", id, "changed"] once per frame in which the entries changed
    /// ["filelist", id, "closed"] when the list closes
    pub fn follow_filelist(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var list_id: FileList.Id = undefined;
        if (!try ctx.args.match(.{tp.extract(&list_id)})) return error.InvalidFollowFilelistArgument;
        const fl = self.filelists.get(list_id) orelse return error.FileListNotFound;
        try fl.follow(reply);
    }
    pub const follow_filelist_meta: Meta = .{ .arguments = &.{.integer} };

    /// ["line", number, text] for each line, without the line ending
    /// long lines (more than max_text_reply) are chunked with the same number
    pub fn get_buffer_text(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: Buffer.Id = undefined;
        var first: usize = 1;
        var last: usize = std.math.maxInt(usize);
        if (!(try ctx.args.match(.{Buffer.Id.extractCoerce(&id)}) or
            try ctx.args.match(.{ Buffer.Id.extractCoerce(&id), tp.extract(&first), tp.extract(&last) })))
            return error.InvalidGetBufferTextArgument;
        if (first < 1) return error.InvalidGetBufferTextArgument;
        const buffer = self.buffer_manager.buffer_from_id(id) orelse return error.BufferNotFound;
        try send_lines(reply, buffer.store_to_string_cached(buffer.root, .lf), first, last);
    }
    pub const get_buffer_text_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer } };

    /// ["diagnostic", BUFID, severity, [begin_line, begin_column, end_line, end_column], source, code, message]
    pub fn get_diagnostics(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: Buffer.Id = undefined;
        const filter = if (try ctx.args.match(.{Buffer.Id.extractCoerce(&id)}))
            self.buffer_manager.buffer_from_id(id) orelse return error.BufferNotFound
        else if (try ctx.args.match(.{}))
            null
        else
            return error.InvalidGetDiagnosticsArgument;
        for (0..self.get_view_count()) |n| {
            const editor = self.get_editor_for_view(n) orelse continue;
            const buffer = editor.buffer orelse continue;
            if (filter) |b| if (b != buffer) continue;
            for (editor.diagnostics.items) |*diag| {
                const sel = diag.sel;
                try reply.send(.{
                    "diagnostic",
                    buffer.id,
                    diag.get_severity(),
                    .{ sel.begin.row + 1, sel.begin.col + 1, sel.end.row + 1, sel.end.col + 1 },
                    diag.source,
                    diag.code,
                    diag.message,
                }).check();
            }
        }
    }
    pub const get_diagnostics_meta: Meta = .{ .arguments = &.{.integer} };

    /// ["selection", number, text] for each selection of the active
    /// editor, or editor of the supplied buffer. Long selections (more
    /// than max_text_reply) are chunked with the same number
    pub fn get_selection_text(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        var id: Buffer.Id = undefined;
        const editor = if (try ctx.args.match(.{Buffer.Id.extractCoerce(&id)}))
            self.get_editor_for_buffer(self.buffer_manager.buffer_from_id(id) orelse return error.BufferNotFound)
        else if (try ctx.args.match(.{}))
            self.get_active_editor()
        else
            return error.InvalidGetSelectionTextArgument;
        const ed_ = editor orelse return;
        var number: usize = 0;
        var i = ed_.cursels.items.len;
        while (i > 0) : (i -= 1) {
            const cursel = ed_.cursels.items[i - 1] orelse continue;
            number += 1;
            var sel = cursel.selection orelse continue;
            sel.normalize();
            const text = try ed_.get_selection(sel, self.allocator);
            defer self.allocator.free(text);
            var rest: []const u8 = text;
            while (true) {
                const piece = utf8_prefix(rest, max_text_reply);
                try reply.send(.{ "selection", number, piece }).check();
                rest = rest[piece.len..];
                if (rest.len == 0) break;
            }
        }
    }
    pub const get_selection_text_meta: Meta = .{ .arguments = &.{.integer} };

    /// ["line", number, text] for lines first to last (1-based) of text, without the line ending
    fn send_lines(reply: command.Reply, text: []const u8, first: usize, last: usize) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line: usize = 1;
        while (lines.next()) |line_text| : (line += 1) {
            if (line < first) continue;
            if (line > last) break;
            var rest = line_text;
            while (true) {
                const piece = utf8_prefix(rest, max_text_reply);
                try reply.send(.{ "line", line, piece }).check();
                rest = rest[piece.len..];
                if (rest.len == 0) break;
            }
        }
    }

    /// [line, column, selection] for each cursor, primary cursor first, 1-based
    fn write_cursors(writer: *std.Io.Writer, editor: *ed.Editor) !void {
        var count: usize = 0;
        for (editor.cursels.items) |cursel| if (cursel != null) {
            count += 1;
        };
        try cbor.writeArrayHeader(writer, count);
        var i = editor.cursels.items.len;
        while (i > 0) : (i -= 1) {
            const cursel = editor.cursels.items[i - 1] orelse continue;
            try cbor.writeArrayHeader(writer, 3);
            try cbor.writeValue(writer, cursel.cursor.row + 1);
            try cbor.writeValue(writer, cursel.cursor.col + 1);
            if (cursel.selection) |sel|
                try cbor.writeValue(writer, .{ sel.begin.row + 1, sel.begin.col + 1, sel.end.row + 1, sel.end.col + 1 })
            else
                try cbor.writeValue(writer, null);
        }
    }

    pub fn focus_terminal_id(self: *Self, ctx: Ctx) Result {
        var id: u64 = 0;
        if (!try ctx.args.match(.{tp.extract(&id)})) return error.InvalidTerminalIdArgument;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        _ = try self.open_terminal_panel(vt, .{ .focus = true });
    }
    pub const focus_terminal_id_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn unfocus_terminal_id(self: *Self, ctx: Ctx) Result {
        var id: u64 = 0;
        if (!try ctx.args.match(.{tp.extract(&id)})) return error.InvalidTerminalIdArgument;
        const vt = Vt.Manager.by_id(id) orelse return error.TerminalNotFound;
        if (self.terminal_view_of(vt)) |tv| tv.unfocus();
    }
    pub const unfocus_terminal_id_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn maximize_panel(self: *Self, _: Ctx) Result {
        self.bottom_area.set_maximized(true);
    }
    pub const maximize_panel_meta: Meta = .{};

    pub fn unmaximize_panel(self: *Self, _: Ctx) Result {
        self.bottom_area.set_maximized(false);
    }
    pub const unmaximize_panel_meta: Meta = .{};

    pub fn close_terminal(self: *Self, ctx: Ctx) Result {
        var ref: usize = 0;
        const vt: ?*const Vt = if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&ref)}))
            @ptrFromInt(ref)
        else if (self.current_terminal()) |tv|
            tv.vt
        else
            null;
        const f = if (vt) |vt_| self.terminal_panel(vt_) else null;
        if (f) |f_| {
            if (self.terminal_close_will_quit(vt.?)) self.block_quit_render();
            self.bottom_area.close(f_.panel.id);
        }
    }
    pub const close_terminal_meta: Meta = .{ .description = "Close terminal", .arguments = &.{.integer} };

    pub fn close_terminal_on_exit(self: *Self, ctx: Ctx) Result {
        var ref: usize = 0;
        if (!(cbor.match(ctx.args.buf, .{tp.extract(&ref)}) catch false and ref != 0)) return;
        for (Vt.Manager.all()) |vt| if (@intFromPtr(vt) == ref) {
            if (self.terminal_close_will_quit(vt)) self.block_quit_render();
            if (self.terminal_panel(vt)) |f| return self.bottom_area.remove(f, .if_focused);
            break;
        };
        Vt.Manager.reap_ref(ref);
    }
    pub const close_terminal_on_exit_meta: Meta = .{};

    pub fn filelist_close(self: *Self, ctx: Ctx) Result {
        var list_id: FileList.Id = undefined;
        if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&list_id)}))
            return self.close_filelist_by_id(list_id);
        const fl = self.active_filelist() orelse return;
        self.close_filelist_by_id(fl.list_id);
    }
    pub const filelist_close_meta: Meta = .{ .description = "Close", .arguments = &.{.integer} };

    pub fn jump_back(self: *Self, ctx: Ctx) Result {
        var same_file: bool = false;
        _ = ctx.args.match(.{tp.extract(&same_file)}) catch false;
        try self.location_history_.back(if (same_file) self.get_active_file_path() else null, location_jump);
    }
    pub const jump_back_meta: Meta = .{ .description = "Go back to previous location" };

    pub fn jump_forward(self: *Self, ctx: Ctx) Result {
        var same_file: bool = false;
        _ = ctx.args.match(.{tp.extract(&same_file)}) catch false;
        try self.location_history_.forward(if (same_file) self.get_active_file_path() else null, location_jump);
    }
    pub const jump_forward_meta: Meta = .{ .description = "Go forward to next location" };

    pub fn info_jump_back(self: *Self, _: Ctx) Result {
        const info = (self.focused_panel() orelse return).cast(info_view) orelse return;
        self.info_jump(info, .back);
    }
    pub const info_jump_back_meta: Meta = .{ .description = "Go back to previous location (info view)" };

    pub fn info_jump_forward(self: *Self, _: Ctx) Result {
        const info = (self.focused_panel() orelse return).cast(info_view) orelse return;
        self.info_jump(info, .forward);
    }
    pub const info_jump_forward_meta: Meta = .{ .description = "Go forward to next location (info view)" };

    pub fn show_home(self: *Self, _: Ctx) Result {
        if (self.quit_on_document_close and self.quit_if_idle()) return;
        try self.create_home();
    }
    pub const show_home_meta: Meta = .{};

    pub fn add_split(self: *Self, _: Ctx) Result {
        return self.create_home_split();
    }
    pub const add_split_meta: Meta = .{ .description = "Add split view" };

    pub fn open_keybind_reference(self: *Self, ctx: Ctx) Result {
        var base: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&base)}))
            return error.InvalidKeybindReferenceArgument;
        const content = keybind.get_builtin_namespace(base) orelse return;
        const first = self.active_view;
        var name_buf: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s} (builtin keybindings)", .{base}) catch base;
        for (0..self.views.widgets.items.len) |view|
            if (std.mem.eql(u8, self.get_file_for_view(view) orelse continue, name)) return;
        try self.create_home_split();
        try self.create_editor(ctx.now);
        try command.executeName("open_scratch_buffer", command.fmt(.{ name, content, "json" }));
        try self.focus_view(first);
    }
    pub const open_keybind_reference_meta: Meta = .{ .arguments = &.{.string} };

    pub fn close_split(self: *Self, ctx: Ctx) Result {
        if (self.views.widgets.items.len == 1 and self.views.widgets.items[0].widget.dynamic_cast(home) != null)
            return command.executeName("quit", .empty_from(ctx));
        self.remove_view(self.active_view);
    }
    pub const close_split_meta: Meta = .{ .description = "Close split view" };

    pub fn close_view(self: *Self, ctx: Ctx) Result {
        var view: usize = undefined;
        if (!try ctx.args.match(.{tp.extract(&view)})) return error.InvalidCloseViewArgument;
        self.remove_view(view);
    }
    pub const close_view_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn close_splits(self: *Self, _: Ctx) Result {
        while (self.views.widgets.items.len > 1)
            self.remove_view(1);
    }
    pub const close_splits_meta: Meta = .{ .description = "Close all split views" };

    pub fn focus_split(self: *Self, ctx: Ctx) Result {
        var n: usize = undefined;
        if (!try ctx.args.match(.{tp.extract(&n)})) return error.InvalidFocusSplitArgument;
        try self.focus_view(n);
    }
    pub const focus_split_meta: Meta = .{ .description = "Focus split view", .arguments = &.{.integer} };

    pub fn focus_next_split(self: *Self, _: Ctx) Result {
        if (self.active_view + 1 < self.views.widgets.items.len)
            try self.focus_view(self.active_view + 1);
    }
    pub const focus_next_split_meta: Meta = .{ .description = "Focus next split view" };

    pub fn focus_prev_split(self: *Self, _: Ctx) Result {
        if (self.active_view > 0)
            try self.focus_view(self.active_view - 1);
    }
    pub const focus_prev_split_meta: Meta = .{ .description = "Focus previous split view" };

    pub fn gutter_mode_next(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        const mode: ?@import("config").LineNumberMode = if (config.gutter_line_numbers_mode) |mode| switch (mode) {
            .none => null,
            else => @fromBackingInt(@intCast(@backingInt(mode) + 1)),
        } else .absolute;

        config.gutter_line_numbers_mode = mode;
        try tui.save_config();
        try tp.self_pid().send(.{ "line_number_mode", mode });
        if (mode) |m|
            std.log.info("line number mode {t}", .{m})
        else
            std.log.info("input mode determines line number mode", .{});
    }
    pub const gutter_mode_next_meta: Meta = .{ .description = "Next line number mode" };

    pub fn gutter_style_next(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.gutter_line_numbers_style = switch (config.gutter_line_numbers_style) {
            .ascii => .digital,
            .digital => .subscript,
            .subscript => .superscript,
            .superscript => .ascii,
        };
        try tui.save_config();
        try tp.self_pid().send(.{ "line_number_style", config.gutter_line_numbers_style });
    }
    pub const gutter_style_next_meta: Meta = .{ .description = "Next line number style" };

    pub fn toggle_inline_vcs_blame(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.inline_vcs_blame = !config.inline_vcs_blame;
        try tui.save_config();
    }
    pub const toggle_inline_vcs_blame_meta: Meta = .{ .description = "Toggle inline VCS blame info" };

    pub fn toggle_inline_vcs_diff(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.inline_vcs_diff = switch (config.inline_vcs_diff) {
            .none => .words,
            .words => .none,
        };
        try tui.save_config();
        try tp.self_pid().send(.{ "inline_vcs_diff", config.inline_vcs_diff });
        std.log.info("inline diff {t}", .{config.inline_vcs_diff});
    }
    pub const toggle_inline_vcs_diff_meta: Meta = .{ .description = "Toggle inline VCS diff" };

    pub fn toggle_inline_diagnostics(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.inline_diagnostics = switch (config.inline_diagnostics) {
            .none => .undercurl,
            .undercurl => .indicator,
            .indicator => .text,
            .text => .all,
            .all => .none,
        };
        const logger = log.logger("diagnostics");
        defer logger.deinit();
        defer logger.print("inline diagnostics {t}", .{config.inline_diagnostics});
        try tui.save_config();
    }
    pub const toggle_inline_diagnostics_meta: Meta = .{ .description = "Toggle inline diagnostics" };

    pub fn toggle_gutter_diffs(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.gutter_diffs = !config.gutter_diffs;
        try tui.save_config();
    }
    pub const toggle_gutter_diffs_meta: Meta = .{ .description = "Toggle gutter diff markers" };

    pub fn toggle_scrollbar_marks(_: *Self, _: Ctx) Result {
        const config = tui.config_mut();
        config.scrollbar_marks = !config.scrollbar_marks;
        try tui.save_config();
    }
    pub const toggle_scrollbar_marks_meta: Meta = .{ .description = "Toggle scrollbar marks" };

    pub fn goto_next_file_or_diagnostic(self: *Self, ctx: Ctx) Result {
        if (self.has_panel_view(filelist_view)) {
            const cmd = if (self.active_filelist()) |fl| fl.next_command orelse "goto_next_file" else "goto_next_file";
            try command.executeName(cmd, ctx);
        } else {
            try command.executeName("goto_next_diagnostic", ctx);
        }
    }
    pub const goto_next_file_or_diagnostic_meta: Meta = .{ .description = "Go to next file or diagnostic" };

    pub fn goto_prev_file_or_diagnostic(self: *Self, ctx: Ctx) Result {
        if (self.has_panel_view(filelist_view)) {
            const cmd = if (self.active_filelist()) |fl| fl.prev_command orelse "goto_prev_file" else "goto_prev_file";
            try command.executeName(cmd, ctx);
        } else {
            try command.executeName("goto_prev_diagnostic", ctx);
        }
    }
    pub const goto_prev_file_or_diagnostic_meta: Meta = .{ .description = "Go to previous file or diagnostic" };

    pub fn add_diagnostic(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var source: []const u8 = undefined;
        var code: []const u8 = undefined;
        var message: []const u8 = undefined;
        var severity: i32 = 0;
        var sel: ed.Selection = .{};
        var rendered: []const u8 = "";
        var related: cbor.Raw = .empty;
        var code_href: []const u8 = "";
        if (!try ctx.args.match(.{
            tp.extract(&file_path),
            tp.extract(&source),
            tp.extract(&code),
            tp.extract(&message),
            tp.extract(&severity),
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
            tp.extract(&rendered),
            cbor.extract(&related),
            tp.extract(&code_href),
        }) and !try ctx.args.match(.{
            tp.extract(&file_path),
            tp.extract(&source),
            tp.extract(&code),
            tp.extract(&message),
            tp.extract(&severity),
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
            tp.extract(&rendered),
            cbor.extract(&related),
        }) and !try ctx.args.match(.{
            tp.extract(&file_path),
            tp.extract(&source),
            tp.extract(&code),
            tp.extract(&message),
            tp.extract(&severity),
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
        })) return error.InvalidAddDiagnosticArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_editor_for_file(file_path)) |editor| {
            try editor.add_diagnostic(file_path, source, code, message, severity, sel, rendered, related.bytes, code_href);
            if (!tui.config().show_local_diagnostics_in_panel)
                return;
        }
        if (!self.has_panel_view(filelist_view) and !tui.config().auto_open_panel_for_diagnostics) {
            return;
        }
        self.bottom_area.unmaximize_hidden();
        const list = try self.filelists.get_or_create_singleton(.diagnostics);
        try self.add_filelist_entry(
            list.list_id,
            file_path,
            sel.begin.row + 1,
            sel.begin.col,
            sel.end.row + 1,
            sel.end.col,
            message,
            ed.Diagnostic.to_severity(severity),
            .background,
        );
    }
    pub const add_diagnostic_meta: Meta = .{ .arguments = &.{ .string, .string, .string, .string, .integer, .integer, .integer, .integer, .integer, .string, .array, .string } };

    pub fn add_completion(self: *Self, ctx: Ctx) Result {
        var token: u32 = undefined;
        var row: usize = undefined;
        var col: usize = undefined;
        var is_incomplete: bool = undefined;

        if (!try ctx.args.match(.{
            tp.extract(&token),
            tp.string, // file_path
            tp.extract(&row),
            tp.extract(&col),
            tp.extract(&is_incomplete),
            tp.more,
        })) return error.InvalidAddDiagnosticArgument;
        if (self.get_editor_for_completion(token)) |editor|
            try editor.add_completion(token, row, col, is_incomplete, ctx.args);
    }
    pub const add_completion_meta: Meta = .{
        .arguments = &.{
            .integer, // token
            .string, // file_path
            .integer, // row
            .integer, // col
            .boolean, // is_incomplete
            .string, // label
            .string, // label_detail
            .string, // label_description
            .integer, // kind
            .string, // detail
            .string, // documentation
            .string, // documentation_kind
            .string, // sortText
            .string, // insertText
            .integer, // insertTextFormat
            .string, // textEdit_newText
            .any, // insert range or null
            .any, // replace range or null
            .array, // additionalTextEdits
            .any, // item
        },
    };

    pub fn add_document_symbol_done(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;

        if (!try ctx.args.match(.{
            tp.extract(&file_path),
        })) return error.InvalidAddDiagnosticArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_active_editor()) |editor| if (std.mem.eql(u8, file_path, editor.file_path orelse "")) {
            self.symbols_complete = true;
            try tui.open_overlay(@import("mode/overlay/symbol_palette.zig").Type, .empty_from(ctx));
            tui.need_render(@src());
        };
    }
    pub const add_document_symbol_done_meta: Meta = .{
        .arguments = &.{
            .string, // file_path
        },
    };

    pub fn add_document_symbol(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var name: []const u8 = undefined;
        var parent: []const u8 = undefined;
        var kind: u8 = 0;
        if (!try ctx.args.match(.{
            tp.extract(&file_path),
            tp.extract(&name),
            tp.extract(&parent),
            tp.extract(&kind),
            tp.more,
        })) return error.InvalidAddDiagnosticArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_active_editor()) |editor| if (std.mem.eql(u8, file_path, editor.file_path orelse "")) {
            self.symbols_complete = false;
            try self.symbols.appendSlice(self.allocator, ctx.args.buf);
        };
    }
    pub const add_document_symbol_meta: Meta = .{
        .arguments = &.{
            .string, // file_path
            .string, // name
            .string, // parent_name
            .integer, // kind
            .integer, // range.begin.row
            .integer, // range.begin.col
            .integer, // range.end.row
            .integer, // range.end.col
            .array, // tags
            .integer, // selectionRange.begin.row
            .integer, // selectionRange.begin.col
            .integer, // selectionRange.end.row
            .integer, // selectionRange.end.col
            .boolean, // deprecated
            .string, //detail
            .integer, //depth
        },
    };

    pub fn apply_workspace_edit(self: *Self, ctx: Ctx) Result {
        var workspace_edit: []const u8 = undefined;
        var reply: []const u8 = &.{};
        var step: WorkspaceEditStep = .start;
        if (!(try ctx.args.match(.{tp.extract_cbor(&workspace_edit)}) or
            try ctx.args.match(.{ tp.extract_cbor(&workspace_edit), tp.extract_cbor(&reply) }) or
            try ctx.args.match(.{ tp.extract_cbor(&workspace_edit), tp.extract_cbor(&reply), tp.extract(&step) })))
            return error.InvalidApplyWorkspaceEditArgument;

        var remote_reply_buf: [64]u8 = undefined;
        if (reply.len == 0) if (ctx.reply) |remote| {
            reply = cbor.fmt(&remote_reply_buf, .{ "remote_reply", remote.piid, remote.id });
            ctx.set_async_response();
        };
        apply_workspace_edit_files(self, workspace_edit, reply, step, ctx) catch |e| {
            // a resumed step has no dispatcher to ack the error to the remote client
            if (ctx.reply == null) self.workspace_edit_done(reply, .failed, "", @errorName(e));
            return e;
        };
    }
    pub const apply_workspace_edit_meta: Meta = .{ .arguments = &.{.array} };

    fn apply_workspace_edit_files(self: *Self, workspace_edit: []const u8, reply: []const u8, step_arg: WorkspaceEditStep, ctx: Ctx) Result {
        var step = step_arg;
        var iter = workspace_edit;
        var files = try cbor.decodeArrayHeader(&iter);
        while (files > 0) : (files -= 1) {
            const resume_: WorkspaceEditResume = .{ .files = files, .bytes = iter, .reply = reply };
            const step_ = step;
            step = .start;
            var file_path: []const u8 = undefined;
            var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var version: ?usize = null;
            var text_edits: []const u8 = undefined;
            if (!try cbor.matchValue(&iter, .{ cbor.extract(&file_path), cbor.extract(&version), cbor.extract_cbor(&text_edits) })) {
                var operation: FileOperation = undefined;
                if (!try cbor.matchValue(&iter, .{
                    cbor.extract(&operation.kind),
                    cbor.extract(&operation.path),
                    cbor.extract(&operation.to_path),
                    cbor.extract(&operation.conflict),
                    cbor.extract(&operation.scope),
                })) return error.InvalidApplyWorkspaceEditArgument;
                var to_path_buf: [std.fs.max_path_bytes]u8 = undefined;
                operation.path = project_manager.normalize_file_path(operation.path, &file_path_buf);
                operation.to_path = project_manager.normalize_file_path(operation.to_path, &to_path_buf);
                switch (try self.apply_file_operation(operation, step_, resume_, ctx)) {
                    .done => continue,
                    .pending => return,
                }
            }
            file_path = project_manager.normalize_file_path(file_path, &file_path_buf);

            if (step_ != .loaded and self.buffer_manager.needs_load(file_path))
                return self.load_for_workspace_edit(file_path, resume_);
            if (step_ == .loaded) if (self.buffer_manager.get_buffer_for_file(file_path)) |new_buffer| if (!new_buffer.file_exists) {
                self.buffer_manager.delete_buffer(new_buffer);
                return self.workspace_edit_failed(file_path, text_edits, "file does not exist", reply);
            };
            const buffer = try self.buffer_manager.open_file(file_path, ctx.now);

            const has_base_hash = if (EditSet.Iterator.init(.{ .bytes = text_edits })) |edits| edits.tail.base_hash != null else |_| false;
            if (!has_base_hash) if (version) |version_| if (version_ != buffer.lsp_version) {
                var reason_buf: [128]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "the edit is for document version {d}, but the document is at version {d}, try again", .{ version_, buffer.lsp_version }) catch "document changed";
                return self.workspace_edit_failed(file_path, text_edits, reason, reply);
            };

            self.apply_text_edits_to_buffer(buffer, text_edits, ctx.now) catch |e|
                return self.workspace_edit_failed(file_path, text_edits, switch (e) {
                    error.BaseMismatch => "the document changed since the edit was computed, try again",
                    else => @errorName(e),
                }, reply);
        }
        self.workspace_edit_done(reply, .applied, "", "");
    }

    pub fn apply_workspace_edit_cancelled(self: *Self, ctx: Ctx) Result {
        var reply: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract_cbor(&reply)}))
            return error.InvalidApplyWorkspaceEditArgument;
        self.workspace_edit_done(reply, .failed, "", "cancelled");
    }
    pub const apply_workspace_edit_cancelled_meta: Meta = .{ .arguments = &.{.array} };

    pub fn apply_workspace_edit_load_failed(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var reply: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&file_path), tp.extract_cbor(&reply) }))
            return error.InvalidApplyWorkspaceEditArgument;
        return self.workspace_edit_failed(file_path, &.{}, "failed to load file", reply);
    }
    pub const apply_workspace_edit_load_failed_meta: Meta = .{ .arguments = &.{ .string, .array } };

    pub fn code_actions_result(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var token: u32 = undefined;
        var entries: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&token), tp.extract_cbor(&entries) }))
            return error.InvalidCodeActionsResultArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_editor_for_file(file_path)) |editor|
            try editor.code_actions_result(token, .{ .bytes = entries });
    }
    pub const code_actions_result_meta: Meta = .{
        .arguments = &.{
            .string, // file_path
            .integer, // token
            .array, // code action entries
        },
    };

    pub fn completion_resolved(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        var token: u32 = undefined;
        var text_edits: []const u8 = undefined;

        if (!try ctx.args.match(.{
            tp.extract(&file_path),
            tp.extract(&token),
            tp.extract_cbor(&text_edits),
        })) return error.InvalidCompletionResolvedArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_editor_for_file(file_path)) |editor|
            try editor.completion_resolved(token, .{ .bytes = text_edits }, ctx.now);
    }
    pub const completion_resolved_meta: Meta = .{
        .arguments = &.{
            .string, // file_path
            .integer, // token
            .array, // text_edits or null
        },
    };

    pub fn add_completion_done(self: *Self, ctx: Ctx) Result {
        var token: u32 = undefined;

        if (!try ctx.args.match(.{
            tp.extract(&token),
            tp.more,
        })) return error.InvalidAddDiagnosticArgument;
        const editor = self.get_editor_for_completion(token) orelse return;
        editor.add_completion_done(token);
        return self.completion_source_changed(editor, token, ctx);
    }

    pub const add_completion_done_meta: Meta = .{
        .arguments = &.{
            .integer, // token
            .string, // file_path
            .integer, // row
            .integer, // col
        },
    };

    /// replies ["completion_provider", id], then sends completion requests on the same reply
    pub fn register_completion_provider(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return error.RemoteClientRequired;
        var registration: cbor.Raw = .empty;
        if (!try ctx.args.match(.{tp.extract(&registration)}))
            return error.InvalidRegisterCompletionProviderArgument;
        const id = try self.completion_providers.register(self.allocator, registration, reply);
        errdefer self.completion_providers.remove(self.allocator, id);
        const provider = self.completion_providers.get(id) orelse return error.InvalidCompletionProvider;
        if (tui.egc_chunk_width(provider.tag, 0, 1) > CompletionProviders.max_tag_cols)
            return error.CompletionProviderTagTooLong;
        const actor = tp.pid.from_id(reply.piid) orelse return error.Dead;
        defer actor.deinit();
        try actor.link();
        try reply.send(.{ "completion_provider", id }).check();
    }
    pub const register_completion_provider_meta: Meta = .{
        .description = "Register a remote completion provider",
        .arguments = &.{.object},
    };

    pub fn provide_completions(self: *Self, ctx: Ctx) Result {
        var token: u32 = 0;
        var id: CompletionProviders.Id = 0;
        var items: cbor.Raw = .empty;
        var progress: CompletionProviders.Progress = .final;
        if (!(try ctx.args.match(.{ tp.extract(&token), tp.extract(&id), tp.extract(&items) }) or
            try ctx.args.match(.{ tp.extract(&token), tp.extract(&id), tp.extract(&items), tp.extract(&progress) })))
            return error.InvalidProvideCompletionsArgument;
        if (self.completion_providers.get(id) == null) return error.UnknownCompletionProvider;
        const editor = self.get_editor_for_completion(token) orelse return;
        try editor.provide_completions(token, id, items, progress);
        return self.completion_source_changed(editor, token, ctx);
    }
    pub const provide_completions_meta: Meta = .{
        .arguments = &.{
            .integer, // token
            .integer, // provider id
            .array, // items - LSP CompletionItems
            .string, // more or final
        },
    };

    pub fn completion_timeout(self: *Self, ctx: Ctx) Result {
        var token: u32 = 0;
        if (!try ctx.args.match(.{tp.extract(&token)}))
            return error.InvalidCompletionTimeoutArgument;
        const editor = self.get_editor_for_completion(token) orelse return;
        editor.completion_timeout(token);
        return self.completion_source_changed(editor, token, ctx);
    }
    pub const completion_timeout_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn completion_indicator(self: *Self, ctx: Ctx) Result {
        var token: u32 = 0;
        if (!try ctx.args.match(.{tp.extract(&token)}))
            return error.InvalidCompletionIndicatorArgument;
        const editor = self.get_editor_for_completion(token) orelse return;
        editor.completion_indicator(token);
    }
    pub const completion_indicator_meta: Meta = .{ .arguments = &.{.integer} };

    /// ["completion_provider", id, name, tag, file_types, trigger_chars, priority] for each registration
    pub fn get_completion_providers(self: *Self, ctx: Ctx) Result {
        const reply = ctx.reply orelse return;
        for (self.completion_providers.providers.items) |provider|
            try reply.send(.{
                "completion_provider",
                provider.id,
                provider.name,
                provider.tag,
                provider.file_types,
                provider.trigger_chars,
                provider.priority,
            }).check();
    }
    pub const get_completion_providers_meta: Meta = .{};

    pub fn rename_symbol_item(self: *Self, ctx: Ctx) Result {
        var iter = ctx.args.buf;
        var len = try cbor.decodeArrayHeader(&iter);
        var first = true;
        while (len != 0) : (len -= 1) {
            if (try cbor.decodeArrayHeader(&iter) != 7) return error.InvalidRenameSymbolItemArgument;
            var file_path: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &file_path)) return error.MissingArgument;
            var sel: ed.Selection = .{};
            if (!try cbor.matchInt(usize, &iter, &sel.begin.row)) return error.MissingArgument;
            if (!try cbor.matchInt(usize, &iter, &sel.begin.col)) return error.MissingArgument;
            if (!try cbor.matchInt(usize, &iter, &sel.end.row)) return error.MissingArgument;
            if (!try cbor.matchInt(usize, &iter, &sel.end.col)) return error.MissingArgument;
            var new_text: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &new_text)) return error.MissingArgument;
            var line_text: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &line_text)) return error.MissingArgument;

            var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
            const editor = self.get_editor_for_file(file_path) orelse continue;
            const primary_cursor = editor.get_primary().cursor;

            if (std.mem.eql(u8, file_path, editor.file_path orelse "")) {
                if (len == 1 and sel.begin.row == 0 and sel.begin.col == 0 and sel.end.row > 0) //probably a full file edit
                    return editor.add_cursors_from_content_diff(new_text);
                try editor.add_cursor_from_selection(sel, if (first) .cancel else .push);
                first = false;
            } else {
                const ref_list = try self.filelists.get_or_create_singleton(.references);
                try self.add_filelist_entry(
                    ref_list.list_id,
                    file_path,
                    sel.begin.row + 1,
                    sel.begin.col,
                    sel.end.row + 1,
                    sel.end.col,
                    line_text,
                    .Information,
                    .foreground,
                );
            }
            try editor.set_primary_selection_from_cursor(primary_cursor);
        }
    }
    pub const rename_symbol_item_meta: Meta = .{ .arguments = &.{.array} };
    pub const rename_symbol_item_elem_meta: Meta = .{ .arguments = &.{ .string, .integer, .integer, .integer, .integer, .string } };

    pub fn clear_diagnostics(self: *Self, ctx: Ctx) Result {
        var file_path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&file_path)})) return error.InvalidClearDiagnosticsArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        file_path = project_manager.normalize_file_path(file_path, &file_path_buf);
        if (self.get_editor_for_file(file_path)) |editor|
            editor.clear_diagnostics();

        if (self.filelists.find_by_kind(.diagnostics)) |list| {
            self.clear_find_in_files_results(list.list_id);
            self.close_filelist_panel(list.list_id);
        }
    }
    pub const clear_diagnostics_meta: Meta = .{ .arguments = &.{.string} };

    pub fn show_diagnostics(self: *Self, _: Ctx) Result {
        const editor = self.get_active_editor() orelse return;
        const list = try self.filelists.get_or_create_singleton(.diagnostics);
        self.clear_find_in_files_results(list.list_id);
        for (editor.diagnostics.items) |diagnostic| {
            try self.add_filelist_entry(
                list.list_id,
                editor.file_path orelse "",
                diagnostic.sel.begin.row + 1,
                diagnostic.sel.begin.col,
                diagnostic.sel.end.row + 1,
                diagnostic.sel.end.col,
                diagnostic.message,
                ed.Diagnostic.to_severity(diagnostic.severity),
                .foreground,
            );
        }
    }
    pub const show_diagnostics_meta: Meta = .{ .description = "Show diagnostics panel" };

    /// open_filelist NAME BUFFER [KIND] replaces the entries of the KIND list named NAME, or creates it
    /// open_filelist ID BUFFER replaces the entries of the list ID
    /// KIND is a FileList.Kind name, the default is "list"
    /// replies ["filelist", id], a list with no entries closes and gives no reply
    pub fn open_filelist(self: *Self, ctx: Ctx) Result {
        var name: []const u8 = undefined;
        var buffer_name: []const u8 = undefined;
        var kind: FileList.Kind = .list;
        var list_id: FileList.Id = undefined;
        const fl = if (try ctx.args.match(.{ tp.extract(&list_id), tp.extract(&buffer_name) }))
            self.filelists.get(list_id) orelse return error.FileListNotFound
        else if (try ctx.args.match(.{ tp.extract(&name), tp.extract(&buffer_name) }) or
            try ctx.args.match(.{ tp.extract(&name), tp.extract(&buffer_name), tp.extract(&kind) }))
        blk: {
            const fl = self.filelists.find_by_label(kind, name) orelse try self.filelists.create(kind);
            self.set_filelist_label(fl.list_id, name);
            break :blk fl;
        } else return error.InvalidOpenFilelistArgument;
        errdefer if (fl.is_empty()) self.close_filelist_by_id(fl.list_id);
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const buffer = self.buffer_manager.get_buffer_for_file(buffer_name) orelse
            self.buffer_manager.get_buffer_for_file(project_manager.normalize_file_path(buffer_name, &file_path_buf)) orelse
            return error.BufferNotFound;
        self.filelists.begin_ingest(fl.list_id);
        var lines = std.mem.splitScalar(u8, buffer.store_to_string_cached(buffer.root, .lf), '\n');
        while (lines.next()) |line| {
            const r = file_link.find_in_line(line) orelse continue;
            if (r.start != 0) continue;
            const f = switch (file_link.parse(line[r.start..r.end]) catch continue) {
                .file => |f| f,
                .dir, .url => continue,
            };
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = project_manager.normalize_file_path(f.path, &path_buf);
            const l = f.line orelse 0;
            const c = (f.column orelse 1) -| 1;
            const end_l = f.end_line orelse l;
            const end_c = if (f.end_column) |end_column| end_column -| 1 else c;
            const description = std.mem.trimStart(u8, line[r.end..], " \t:");
            try self.add_filelist_entry(fl.list_id, path, l, c, end_l, end_c, if (description.len > 0) description else line, .Information, .foreground);
        }
        self.end_filelist_ingest(fl.list_id, true);
        if (fl.is_empty()) return self.close_filelist_by_id(fl.list_id);
        if (ctx.reply) |reply| try reply.send(.{ "filelist", fl.list_id }).check();
    }
    pub const open_filelist_meta: Meta = .{ .arguments = &.{ .any, .string, .string } };

    pub fn open_previous_file(self: *Self, _: Ctx) Result {
        self.show_file_async(self.get_next_mru_buffer(.all) orelse return error.Stop);
    }
    pub const open_previous_file_meta: Meta = .{ .description = "Open the previous file" };

    pub fn open_most_recent_file(self: *Self, _: Ctx) Result {
        if (try project_manager.request_most_recent_file(self.allocator)) |file_path|
            self.show_file_async(file_path);
    }
    pub const open_most_recent_file_meta: Meta = .{ .description = "Open the last changed file" };

    pub fn restore_closed_tab(self: *Self, _: Ctx) Result {
        self.show_file_async(self.get_next_mru_buffer(.hidden) orelse return error.Stop);
    }
    pub const restore_closed_tab_meta: Meta = .{ .description = "Restore last closed tab" };

    pub fn system_paste(_: *Self, _: Ctx) Result {
        tui.request_paste(.clipboard, .focus);
    }
    pub const system_paste_meta: Meta = .{ .description = "Paste from system clipboard" };

    pub fn system_paste_primary(_: *Self, _: Ctx) Result {
        if (builtin.os.tag == .windows and tui.primary_is_clipboard()) return;
        tui.request_paste(.primary_selection, .focus);
    }
    pub const system_paste_primary_meta: Meta = .{ .description = "Paste from primary selection" };

    pub fn find_in_files_query(self: *Self, ctx: Ctx) Result {
        var query: []const u8 = undefined;
        var list_id: FileList.Id = undefined;
        var mode: Buffer.FindMode = tui.config().find_in_files_mode;
        var filter = tui.config().find_in_files_filter;
        const have_list = (try ctx.args.match(.{ tp.extract(&query), tp.extract(&list_id) })) or
            (try ctx.args.match(.{ cbor.extract(&mode), cbor.extract(&filter), tp.extract(&query), tp.extract(&list_id) }));
        if (!have_list and
            !try ctx.args.match(.{tp.extract(&query)}) and
            !try ctx.args.match(.{ cbor.extract(&mode), cbor.extract(&filter), tp.extract(&query) }))
            return error.InvalidFindInFilesQueryArgument;
        const logger = log.logger("find");
        defer logger.deinit();
        logger.print("finding files...", .{});
        const find_f = ripgrep.find_in_files;
        if (std.mem.indexOfScalar(u8, query, '\n')) |_| return;

        const fl = if (have_list)
            self.filelists.get(list_id) orelse return
        else blk: {
            const new = try self.filelists.create(.find_in_files);
            self.set_find_in_files_label(new.list_id, query);
            break :blk new;
        };

        // a previous query's list never received results and is now abandoned
        for (self.filelist_streams.values()) |info| {
            if (info.list_id == fl.list_id) continue;
            if (self.filelists.get(info.list_id)) |prev_fl|
                if (prev_fl.kind == .find_in_files and prev_fl.is_empty()) {
                    self.close_filelist_by_id(info.list_id);
                    break;
                };
        }
        const stream = try self.open_filelist_stream(.find_in_files, .{
            .list_id = fl.list_id,
            .clear_if_empty = true,
        });
        var rg = try find_f(self.allocator, query, mode, filter, "FLS", stream);
        defer rg.deinit();
    }
    pub const find_in_files_query_meta: Meta = .{ .arguments = &.{ .string, .integer } };

    pub fn shell_execute_log(self: *Self, ctx: Ctx) Result {
        if (!try ctx.args.match(.{ tp.string, tp.more }))
            return error.InvalidShellArgument;
        const cmd = @import("expansion.zig").expand_cbor(self.allocator, .{ .bytes = ctx.args.buf }) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(cmd.bytes);
        try shell.execute(self.allocator, .{ .buf = cmd.bytes }, .{
            .out = shell.log_handler,
            .err = shell.log_err_handler,
            .exit = shell.log_exit_err_handler,
        });
    }
    pub const shell_execute_log_meta: Meta = .{ .arguments = &.{.string} };

    pub fn shell_execute_detached(self: *Self, ctx: Ctx) Result {
        if (!try ctx.args.match(.{ tp.string, tp.more }))
            return error.InvalidShellArgument;
        const cmd = @import("expansion.zig").expand_cbor(self.allocator, .{ .bytes = ctx.args.buf }) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(cmd.bytes);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        var iter = cmd.bytes;
        var len = try cbor.decodeArrayHeader(&iter);
        while (len > 0) : (len -= 1) {
            var arg: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &arg)) return error.InvalidShellArgument;
            try argv.append(self.allocator, arg);
        }
        shell.execute_detached(self.allocator, argv.items) catch |e| switch (e) {
            error.ExecutableNotFound => {
                const logger = log.logger("shell");
                defer logger.deinit();
                return logger.print_err("shell_execute_detached", "'{s}' executable not found", .{argv.items[0]});
            },
            else => |e_| return e_,
        };
    }
    pub const shell_execute_detached_meta: Meta = .{ .arguments = &.{.string} };

    pub fn shell_execute_insert(self: *Self, ctx: Ctx) Result {
        if (!try ctx.args.match(.{ tp.string, tp.more }))
            return error.InvalidShellArgument;
        const cmd = @import("expansion.zig").expand_cbor(self.allocator, .{ .bytes = ctx.args.buf }) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(cmd.bytes);
        const handlers = struct {
            fn out(_: usize, parent: tp.pid_ref, _: []const u8, output: []const u8) void {
                var pos: usize = 0;
                var nl_count: usize = 0;
                while (std.mem.indexOfScalarPos(u8, output, pos, '\n')) |next| {
                    pos = next + 1;
                    nl_count += 1;
                }
                const output_ = if (nl_count == 1 and output[output.len - 1] == '\n')
                    if (output.len > 2 and output[output.len - 2] == '\r')
                        output[0 .. output.len - 2]
                    else
                        output[0 .. output.len - 1]
                else
                    output;
                parent.send(.{ "cmd", "insert_chars", .{output_} }) catch {};
            }
        };
        try shell.execute(self.allocator, .{ .buf = cmd.bytes }, .{ .out = handlers.out });
    }
    pub const shell_execute_insert_meta: Meta = .{ .arguments = &.{.string} };

    pub fn shell_execute_stream(self: *Self, ctx: Ctx) Result {
        if (!try ctx.args.match(.{ tp.string, tp.more }))
            return error.InvalidShellArgument;
        const cmd = @import("expansion.zig").expand_cbor(self.allocator, .{ .bytes = ctx.args.buf }) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(cmd.bytes);
        const handlers = struct {
            fn out(context: usize, parent: tp.pid_ref, _: []const u8, output: []const u8) void {
                const buffer_ref: Buffer.Ref = @fromBackingInt(@intCast(context));
                parent.send(.{ "cmd", "shell_execute_stream_output", .{ buffer_ref, output } }) catch {};
            }
            fn exit(context: usize, parent: tp.pid_ref, arg0: []const u8, err_msg: []const u8, exit_code: i64) void {
                const buffer_ref: Buffer.Ref = @fromBackingInt(@intCast(context));
                var buf: [256]u8 = undefined;
                var stream: std.Io.Writer = .fixed(&buf);
                if (exit_code > 0) {
                    stream.print("\n'{s}' terminated {s} exitcode: {d}\n", .{ arg0, err_msg, exit_code }) catch {};
                } else {
                    stream.print("\n'{s}' exited\n", .{arg0}) catch {};
                }
                parent.send(.{ "cmd", "shell_execute_stream_output", .{ buffer_ref, stream.buffered() } }) catch {};
                parent.send(.{ "cmd", "shell_execute_stream_output_complete", .{buffer_ref} }) catch {};
            }
        };
        const editor = self.get_active_editor() orelse return error.Stop;
        const buffer = editor.buffer orelse return error.Stop;
        const buffer_ref = buffer.to_ref();
        try shell.execute(self.allocator, .{ .buf = cmd.bytes }, .{ .context = @backingInt(buffer_ref), .out = handlers.out, .err = handlers.out, .exit = handlers.exit });
    }
    pub const shell_execute_stream_meta: Meta = .{ .arguments = &.{.string} };

    pub fn shell_execute_stream_output(self: *Self, ctx: Ctx) Result {
        var buffer_ref: Buffer.Ref = undefined;
        var output: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&buffer_ref), tp.extract(&output) }))
            return error.InvalidShellOutputArgument;
        const buffer = self.buffer_manager.buffer_from_ref(buffer_ref) orelse return;
        if (self.get_editor_for_buffer(buffer)) |editor| if (editor.buffer) |eb| if (eb == buffer) {
            editor.smart_buffer_append(command.fmt(.{output})) catch {};
            tui.need_render(@src());
            return;
        };
        var cursor: Buffer.Cursor = .{};
        const metrics = self.plane.metrics(1);
        cursor.move_buffer_end(buffer.root, metrics);
        var root_ = buffer.root;
        _, _, root_ = try root_.insert_chars(cursor.row, cursor.col, output, buffer.allocator, metrics);
        buffer.store_undo(&[_]u8{}) catch {};
        buffer.update(root_, root.get_now());
        tui.need_render(@src());
    }
    pub const shell_execute_stream_output_meta: Meta = .{ .arguments = &.{ .integer, .string } };

    pub fn shell_execute_stream_output_complete(self: *Self, ctx: Ctx) Result {
        var buffer_ref: Buffer.Ref = undefined;
        if (!try ctx.args.match(.{tp.extract(&buffer_ref)}))
            return error.InvalidShellOutputCompleteArgument;
        const buffer = self.buffer_manager.buffer_from_ref(buffer_ref) orelse return;
        if (self.get_editor_for_buffer(buffer)) |editor| {
            editor.forced_mark_clean(.empty_from(ctx)) catch {};
            return;
        }
        buffer.mark_clean();
        tui.need_render(@src());
    }
    pub const shell_execute_stream_output_complete_meta: Meta = .{ .arguments = &.{ .integer, .string } };

    pub fn stdin_input_complete(self: *Self, ctx: Ctx) Result {
        var buffer_ref: Buffer.Ref = undefined;
        if (!try ctx.args.match(.{tp.extract(&buffer_ref)}))
            return error.InvalidStdinInputCompleteArgument;
        const buffer = self.buffer_manager.buffer_from_ref(buffer_ref) orelse return;
        if (!buffer.is_ephemeral()) return;
        if (self.get_editor_for_buffer(buffer)) |editor|
            return editor.forced_mark_clean(.empty_from(ctx));
        buffer.mark_clean();
        tui.need_render(@src());
    }
    pub const stdin_input_complete_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn adjust_fontsize(_: *Self, ctx: Ctx) Result {
        var amount: f32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&amount)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "adjust_fontsize"))
            tui.rdr().adjust_fontsize(amount)
        else
            std.log.info("adjust_fontsize not supported", .{});
    }
    pub const adjust_fontsize_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "adjust_fontsize")) "Adjust font size" else &.{},
        .arguments = &.{.float},
    };

    pub fn set_fontsize(_: *Self, ctx: Ctx) Result {
        var fontsize: f32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&fontsize)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "set_fontsize"))
            tui.rdr().set_fontsize(fontsize)
        else
            std.log.info("set_fontsize not supported", .{});
    }
    pub const set_fontsize_meta: Meta = .{ .arguments = &.{.float} };

    pub fn reset_fontsize(_: *Self, _: Ctx) Result {
        if (comptime @hasDecl(tui.renderer, "reset_fontsize"))
            tui.rdr().reset_fontsize()
        else
            std.log.info("reset_fontsize not supported", .{});
    }
    pub const reset_fontsize_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "reset_fontsize")) "Reset font to configured size" else &.{},
    };

    pub fn adjust_fontweight(_: *Self, ctx: Ctx) Result {
        var delta: i32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&delta)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "adjust_fontweight"))
            tui.rdr().adjust_fontweight(delta)
        else
            std.log.info("adjust_fontweight not supported", .{});
    }
    pub const adjust_fontweight_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "adjust_fontweight")) "Adjust font weight" else &.{},
        .arguments = &.{.integer},
    };

    pub fn adjust_lineheight(_: *Self, ctx: Ctx) Result {
        var delta: i32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&delta)}))
            return error.InvalidArgument;
        if (comptime !@hasDecl(tui.renderer, "set_lineheight")) {
            std.log.info("adjust_lineheight not supported", .{});
            return;
        }
        const current = tui.rdr().get_lineheight();
        const pct: u8 = @intCast(std.math.clamp(@as(i32, current) + delta, 50, 200));
        if (pct == current) return;
        tui.rdr().set_lineheight(pct);
        std.log.info("line height {d}%", .{pct});
    }
    pub const adjust_lineheight_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "set_lineheight")) "Adjust line height" else &.{},
        .arguments = &.{.integer},
    };

    pub fn reset_lineheight(_: *Self, _: Ctx) Result {
        if (comptime !@hasDecl(tui.renderer, "set_lineheight")) {
            std.log.info("reset_lineheight not supported", .{});
            return;
        }
        const default = comptime blk: {
            const field = std.meta.fieldInfo(@import("gui_config"), .lineheight);
            break :blk field.attrs.defaultValue(field.type).?;
        };
        tui.rdr().set_lineheight(default);
    }
    pub const reset_lineheight_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "set_lineheight")) "Reset line height to default" else &.{},
    };

    pub fn set_background_opacity(_: *Self, ctx: Ctx) Result {
        var value: f32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&value)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "set_background_opacity"))
            tui.rdr().set_background_opacity(value)
        else
            std.log.info("set_background_opacity not supported", .{});
    }
    pub const set_background_opacity_meta: Meta = .{ .arguments = &.{.float} };

    pub fn adjust_background_opacity(_: *Self, ctx: Ctx) Result {
        var delta: f32 = undefined;
        if (!try ctx.args.match(.{tp.extract(&delta)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "adjust_background_opacity"))
            tui.rdr().adjust_background_opacity(delta)
        else
            std.log.info("adjust_background_opacity not supported", .{});
    }
    pub const adjust_background_opacity_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "adjust_background_opacity")) "Adjust window opacity" else &.{},
        .arguments = &.{.float},
    };

    pub fn reset_background_opacity(_: *Self, _: Ctx) Result {
        if (comptime @hasDecl(tui.renderer, "reset_background_opacity"))
            tui.rdr().reset_background_opacity()
        else
            std.log.info("reset_background_opacity not supported", .{});
    }
    pub const reset_background_opacity_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "reset_background_opacity")) "Reset window opacity" else &.{},
    };

    pub fn toggle_ignore_theme_alpha(_: *Self, _: Ctx) Result {
        if (comptime @hasDecl(tui.renderer, "toggle_ignore_theme_alpha"))
            tui.rdr().toggle_ignore_theme_alpha()
        else
            std.log.info("toggle_ignore_theme_alpha not supported", .{});
    }
    pub const toggle_ignore_theme_alpha_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "toggle_ignore_theme_alpha")) "Toggle theme alpha" else &.{},
    };

    pub fn toggle_fullscreen(_: *Self, _: Ctx) Result {
        if (comptime @hasDecl(tui.renderer, "toggle_fullscreen"))
            tui.rdr().toggle_fullscreen()
        else
            std.log.info("fullscreen mode unavailable", .{});
    }
    pub const toggle_fullscreen_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "toggle_fullscreen")) "Toggle fullscreen" else &.{},
    };

    pub fn set_fontface(_: *Self, ctx: Ctx) Result {
        var fontface: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&fontface)}))
            return error.InvalidArgument;
        if (comptime @hasDecl(tui.renderer, "set_fontface"))
            tui.rdr().set_fontface(fontface)
        else
            std.log.info("set_fontface not supported", .{});
    }
    pub const set_fontface_meta: Meta = .{ .arguments = &.{.float} };

    pub fn reset_fontface(_: *Self, _: Ctx) Result {
        if (comptime @hasDecl(tui.renderer, "reset_fontface"))
            tui.rdr().reset_fontface()
        else
            std.log.info("reset_fontface not supported", .{});
    }
    pub const reset_fontface_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "reset_fontface")) "Reset font to configured face" else &.{},
    };

    pub fn toggle_symbol_rasterizer(_: *Self, _: Ctx) Result {
        if (comptime !@hasDecl(tui.renderer, "set_symbol_rasterizer")) {
            std.log.info("block and line symbols rendered by terminal", .{});
            return;
        }
        const gui_config = @import("gui_config");
        const next: gui_config.SymbolRasterizer = switch (tui.rdr().get_symbol_rasterizer()) {
            .font => .sprite,
            .sprite => .font,
        };
        tui.rdr().set_symbol_rasterizer(next);
        std.log.info("block and line symbols {t}", .{next});
    }
    pub const toggle_symbol_rasterizer_meta: Meta = .{
        .description = if (@hasDecl(tui.renderer, "set_symbol_rasterizer")) "Toggle block and line symbol rasterizer" else &.{},
    };

    pub fn next_tab(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"next_tab"});
    }
    pub const next_tab_meta: Meta = .{ .description = "Switch to next tab" };

    pub fn previous_tab(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"previous_tab"});
    }
    pub const previous_tab_meta: Meta = .{ .description = "Switch to previous tab" };

    pub fn goto_tab(self: *Self, ctx: Ctx) Result {
        var n: usize = undefined;
        if (!try ctx.args.match(.{tp.extract(&n)})) return error.InvalidGotoTabArgument;
        _ = try self.widgets_widget.msg(.{ "goto_tab", n });
    }
    pub const goto_tab_meta: Meta = .{ .description = "Switch to tab by index", .arguments = &.{.integer} };

    pub fn goto_last_tab(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"goto_last_tab"});
    }
    pub const goto_last_tab_meta: Meta = .{ .description = "Switch to last tab" };

    pub fn move_tab_next(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"move_tab_next"});
    }
    pub const move_tab_next_meta: Meta = .{ .description = "Move tab to next position" };

    pub fn move_tab_previous(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"move_tab_previous"});
    }
    pub const move_tab_previous_meta: Meta = .{ .description = "Move tab to previous position" };

    pub fn move_tab_next_split(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"move_tab_next_split"});
    }
    pub const move_tab_next_split_meta: Meta = .{ .description = "Move tab to next split" };

    pub fn move_tab_previous_split(self: *Self, _: Ctx) Result {
        _ = try self.widgets_widget.msg(.{"move_tab_previous_split"});
    }
    pub const move_tab_previous_split_meta: Meta = .{ .description = "Move tab to previous split" };

    pub fn move_tab_next_or_scroll_terminal_down(self: *Self, ctx: Ctx) Result {
        if (self.is_panel_view_showing(terminal_view))
            try command.executeName("terminal_scroll_down", ctx)
        else
            _ = try self.widgets_widget.msg(.{"move_tab_next"});
    }
    pub const move_tab_next_or_scroll_terminal_down_meta: Meta = .{ .description = "Move tab next or scroll terminal down" };

    pub fn move_tab_previous_or_scroll_terminal_up(self: *Self, ctx: Ctx) Result {
        if (self.is_panel_view_showing(terminal_view))
            try command.executeName("terminal_scroll_up", ctx)
        else
            _ = try self.widgets_widget.msg(.{"move_tab_previous"});
    }
    pub const move_tab_previous_or_scroll_terminal_up_meta: Meta = .{ .description = "Move tab previous or scroll terminal up" };

    pub fn place_next_tab(self: *Self, ctx: Ctx) Result {
        var pos: enum { before, after } = undefined;
        var buffer_ref: Buffer.Ref = undefined;
        if (try ctx.args.match(.{ tp.extract(&pos), tp.extract(&buffer_ref) })) {
            _ = try self.widgets_widget.msg(.{ "place_next_tab", pos, buffer_ref });
        } else if (try ctx.args.match(.{"atend"})) {
            _ = try self.widgets_widget.msg(.{ "place_next_tab", "atend" });
        } else return error.InvalidSwapTabsArgument;
    }
    pub const place_next_tab_meta: Meta = .{ .arguments = &.{ .string, .integer } };

    pub fn enable_quit_on_terminal_exit(self: *Self, _: Ctx) Result {
        self.quit_on_terminal_exit = true;
    }
    pub const enable_quit_on_terminal_exit_meta: Meta = .{};

    pub fn enable_quit_on_document_close(self: *Self, _: Ctx) Result {
        self.quit_on_document_close = true;
    }
    pub const enable_quit_on_document_close_meta: Meta = .{};

    pub fn start_terminal_mode(self: *Self, ctx: Ctx) Result {
        var argv: []const u8 = undefined;
        var on_exit: TerminalModeExit = undefined;
        var title: []const u8 = undefined;
        var layout: TerminalModeLayout = undefined;
        var input_mode: terminal_view.InputMode = undefined;
        if (!try ctx.args.match(.{ tp.extract_cbor(&argv), tp.extract(&on_exit), tp.extract(&title), tp.extract(&layout), tp.extract(&input_mode) }))
            return error.InvalidStartTerminalModeArgument;
        if (!conpty_downloader.allow_new_terminal()) return;
        self.start_terminal_mode_terminal(argv, title, on_exit, layout, input_mode) catch |e| {
            std.log.err("terminal mode: cannot start the terminal: {t}", .{e});
            self.block_quit_render();
            tui.post_on_ui_ready(.{ "cmd", "quit_confirmed" });
            return;
        };
        self.quit_on_terminal_exit = true;
    }
    pub const start_terminal_mode_meta: Meta = .{};

    pub fn open_terminal_argv(self: *Self, ctx: Ctx) Result {
        var argv: []const u8 = undefined;
        var on_exit: TerminalModeExit = undefined;
        var title: []const u8 = undefined;
        var track: BufferManager.Track = undefined;
        if (!try ctx.args.match(.{ tp.extract_cbor(&argv), tp.extract(&on_exit), tp.extract(&title), tp.extract(&track) }))
            return error.InvalidOpenTerminalArgvArgument;
        const listener: ?BufferManager.Listener = if (ctx.reply) |reply|
            if (track != .none) .{ .id = reply.id, .track = track, .target = .{ .process = reply.piid } } else null
        else
            null;
        const tv = if (try join_argv(self.allocator, argv)) |command_line| blk: {
            defer self.allocator.free(command_line);
            const terminal_on_exit: @import("config").TerminalOnExit = if (on_exit == .wait) .hold else tui.config().terminal_on_exit;
            break :blk try self.run_in_terminal(command.fmt(.{ command_line, terminal_on_exit }));
        } else try self.run_in_terminal(.empty());
        const v = tv orelse {
            if (listener) |l| _ = l.send(.{ "terminal", "closed" });
            return;
        };
        if (title.len > 0) v.vt.set_title(title);
        if (listener) |l| try v.vt.add_exit_listener(l);
    }
    pub const open_terminal_argv_meta: Meta = .{};
};

const TerminalModeExit = enum { quit, wait };
const TerminalModeLayout = enum { maximized, full_window };

fn join_argv(allocator: std.mem.Allocator, argv_cbor: []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    var iter = argv_cbor;
    var len = try cbor.decodeArrayHeader(&iter);
    while (len > 0) : (len -= 1) {
        var arg: []const u8 = undefined;
        if (!try cbor.matchValue(&iter, cbor.extract(&arg))) return error.InvalidTerminalArgv;
        try argv.append(allocator, arg);
    }
    if (argv.items.len == 0) return null;
    return try Vt.Terminal.command_line.join(allocator, argv.items);
}

fn start_terminal_mode_terminal(self: *Self, argv_cbor: []const u8, title: []const u8, on_exit: TerminalModeExit, layout: TerminalModeLayout, input_mode: terminal_view.InputMode) !void {
    var profile = try Vt.Profile.get_default(self.allocator);
    defer profile.deinit(self.allocator);
    const have_command = if (try join_argv(self.allocator, argv_cbor)) |command_line| blk: {
        self.allocator.free(profile.command);
        profile.command = command_line;
        break :blk true;
    } else false;
    if (on_exit == .wait) profile.on_exit = .hold;
    if (title.len > 0 or have_command) {
        const name = try self.allocator.dupe(u8, title);
        self.allocator.free(profile.name);
        profile.name = name;
    }
    const vt = try Vt.run_new_profile(root.get_io(), self.allocator, profile, 24, 80);
    const tv = try self.open_terminal_panel(vt, .{ .focus = true });
    if (input_mode == .passthrough) try tv.set_input_mode(.passthrough);
    if (layout == .full_window or tui.config().terminal_full_window)
        self.bottom_area.toggle_full_window()
    else
        self.bottom_area.set_maximized(true);
}

fn send_to_editor_followers(self: *Self, editor: *ed.Editor, m: tp.message) void {
    var i: usize = 0;
    while (i < self.editor_followers.items.len) {
        const follower = self.editor_followers.items[i];
        switch (follower.send(.{
            "editor",
            if (editor.buffer) |buffer| buffer.id else null,
            self.get_view_for_editor(editor),
            cbor.Raw{ .bytes = m.buf },
        })) {
            .live => i += 1,
            .dead => _ = self.editor_followers.swapRemove(i),
        }
    }
}

fn no_lsp_error() void {
    const logger = log.logger("editor");
    defer logger.deinit();
    logger.print("no LSP currently in use", .{});
}

pub fn handle_editor_event(self: *Self, editor: *ed.Editor, m: tp.message) tp.result {
    var sel: ed.Selection = undefined;
    self.send_to_editor_followers(editor, m);

    if (try m.match(.{ "E", "location", tp.more }))
        return self.location_update(editor, m);

    if (try m.match(.{ "E", "close" })) {
        if (!self.closing_project) {
            const view = self.get_view_for_editor(editor) orelse {
                if (self.get_next_mru_buffer(.non_hidden)) |file_path|
                    self.show_file_async(file_path);
                return;
            };
            if (self.get_next_mru_buffer_for_view(view, .non_hidden)) |file_path|
                self.show_file_async(file_path)
            else if (self.views.widgets.items.len == 1)
                self.show_home_async()
            else
                tp.self_pid().send(.{ "cmd", "close_view", .{view} }) catch return;
        } else self.show_home_async();
        return;
    }

    if (try m.match(.{ "E", "sel", tp.more })) {
        if (try m.match(.{ tp.any, tp.any, "none" }))
            return self.clear_auto_find(editor);
        var unit: []const u8 = "";
        var size: usize = 0;
        if (try m.match(.{ tp.any, tp.any, tp.extract(&sel.begin.row), tp.extract(&sel.begin.col), tp.extract(&sel.end.row), tp.extract(&sel.end.col), tp.extract(&unit), tp.extract(&size) })) {
            if (!tui.is_interesting_selection(unit, size))
                return self.clear_auto_find(editor);
            if (tui.config().enable_auto_find) {
                if (editor.find_selection_match(sel)) |_| return;
                sel.normalize();
            }
            if (sel.end.row - sel.begin.row > ed.max_match_lines) {
                if (tui.config().enable_auto_find) self.clear_auto_find(editor);
                return;
            }
            const text = editor.get_selection(sel, self.allocator) catch return self.clear_auto_find(editor);
            tui.primary_send_to_system(text);
            if (tui.config().enable_auto_find) {
                if (text.len == 0 or (text.len == 1 and text[0] == ' ')) {
                    self.allocator.free(text);
                    return self.clear_auto_find(editor);
                }
                if (!self.is_last_match_text(text))
                    tp.self_pid().send(.{ "cmd", "find_query", .{ text, "auto_find" } }) catch return;
            } else {
                self.allocator.free(text);
            }
        }
        return;
    }
}

pub fn location_update(self: *Self, editor: *ed.Editor, m: tp.message) tp.result {
    var loc: project_manager.SourceLocation = .{ .src = .{
        .path = editor.file_path orelse return,
        .line = 0,
        .column = 0,
    } };
    const file_path = editor.file_path orelse return;
    const ephemeral = if (editor.buffer) |buffer| buffer.is_ephemeral() else true;

    if (try m.match(.{ tp.any, tp.any, tp.any, tp.extract(&loc.src.line), tp.extract(&loc.src.column) })) {
        if (loc.src.line == 0 and loc.src.column == 0) return;
        project_manager.update_mru(loc, ephemeral) catch {};
        return self.location_history_.update(file_path, .{ .row = loc.src.line + 1, .col = loc.src.column + 1 }, null);
    }

    var sel: location_history.Selection = .{};
    if (try m.match(.{ tp.any, tp.any, tp.any, tp.extract(&loc.src.line), tp.extract(&loc.src.column), tp.extract(&sel.begin.row), tp.extract(&sel.begin.col), tp.extract(&sel.end.row), tp.extract(&sel.end.col) })) {
        project_manager.update_mru(loc, ephemeral) catch {};
        return self.location_history_.update(file_path, .{ .row = loc.src.line + 1, .col = loc.src.column + 1 }, sel);
    }
}

fn location_update_from_editor(self: *Self) void {
    const editor = self.get_active_editor() orelse return;
    const file_path = editor.file_path orelse return;
    const ephemeral = if (editor.buffer) |buffer| buffer.is_ephemeral() else false;
    if (editor.buffer) |buffer|
        buffer.set_last_view(self.active_view);
    const primary = editor.get_primary();
    project_manager.update_mru(.{ .src = .{
        .path = file_path,
        .line = primary.cursor.row,
        .column = primary.cursor.col,
    } }, ephemeral) catch {};
}

fn location_jump(from: tp.pid_ref, file_path: []const u8, cursor: location_history.Cursor, selection: ?location_history.Selection) void {
    if (selection) |sel|
        from.send(.{ "cmd", "navigate", .{
            .file = file_path,
            .goto = .{ cursor.row, cursor.col, sel.begin.row, sel.begin.col, sel.end.row, sel.end.col },
        } }) catch return
    else
        from.send(.{ "cmd", "navigate", .{
            .file = file_path,
            .goto = .{ cursor.row, cursor.col },
        } }) catch return;
}

fn clear_auto_find(self: *Self, editor: *ed.Editor) void {
    editor.clear_matches_if_type(.auto_find);
    self.store_last_match_text(null);
}

fn is_last_match_text(self: *Self, text: []const u8) bool {
    const is = if (self.last_match_text) |old| std.mem.eql(u8, old, text) else false;
    self.store_last_match_text(text);
    return is;
}

fn store_last_match_text(self: *Self, text: ?[]const u8) void {
    if (self.last_match_text) |old|
        self.allocator.free(old);
    self.last_match_text = text;
}

pub fn get_active_view(self: *const Self) usize {
    return self.active_view;
}

pub fn get_view_count(self: *const Self) usize {
    return self.views.widgets.items.len;
}

pub fn get_active_editor(self: *Self) ?*ed.Editor {
    return self.get_editor_for_view(self.active_view);
}

pub const max_text_reply = 16 * 1024;
pub const max_terminal_session = 128;

fn send_filelist_item(reply: command.Reply, idx: usize, entry: *const FileList.Entry) command.Reply.State {
    return reply.send(.{
        "item",
        idx,
        entry.path,
        entry.begin_line + 1,
        entry.begin_pos + 1,
        entry.end_line + 1,
        entry.end_pos + 1,
        @tagName(entry.severity),
        utf8_prefix(entry.lines, max_text_reply),
    });
}

pub fn utf8_prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..if (end == 0) max else end];
}

pub fn get_editor_for_view(self: *Self, view_idx: usize) ?*ed.Editor {
    if (view_idx >= self.get_view_count()) return null;
    const view = self.views.get_at(view_idx) orelse return null;
    const editor = view.get("editor") orelse return null;
    if (editor.dynamic_cast(ed.EditorWidget)) |p| {
        return &p.editor;
    }
    return null;
}

const ForEachEditorFunc = fn (*ed.Editor) void;

pub fn foreach_editor(self: *Self, func: ForEachEditorFunc) void {
    for (self.views.widgets.items) |*view| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p|
            func(&p.editor);
    }
}

fn editorconfig_answer(self: *Self, ctx: command.Context, state: tui.EditorConfigTrust.State) command.Result {
    var entry: []const u8 = undefined;
    if (!try ctx.args.match(.{tp.extract(&entry)}))
        return;
    try tui.editorconfig_trust().answer(entry, state);
    const buffers = try self.buffer_manager.list_unordered(self.allocator);
    defer self.allocator.free(buffers);
    for (buffers) |buffer| buffer_lsp.open_pending(buffer);
    tui.need_render(@src());
}

fn write_wrapped(writer: *std.Io.Writer, text: []const u8, columns: usize, max_lines: usize) std.Io.Writer.Error!void {
    var lines: usize = 0;
    var column: usize = 0;
    var start: usize = 0;
    var iter = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (iter.nextCodepointSlice()) |cp| {
        if (column == columns) {
            lines += 1;
            if (lines == max_lines) return writer.print("{s}…", .{text[start .. iter.i - cp.len]});
            try writer.print("{s}\n", .{text[start .. iter.i - cp.len]});
            start = iter.i - cp.len;
            column = 0;
        }
        column += 1;
    }
    try writer.writeAll(text[start..]);
}

pub fn editorconfig_update(self: *Self, abs_path: []const u8, map: cbor.Raw) void {
    const buffer = self.buffer_manager.get_shown_buffer(abs_path) orelse return;
    buffer_lsp.open_pending(buffer);
    const editor = self.get_editor_for_buffer(buffer) orelse return;
    editor.apply_editorconfig_values(map) catch |e| std.log.err("editorconfig: {t}", .{e});
}

pub fn clear_editorconfig_values(self: *Self) void {
    self.foreach_editor(ed.Editor.clear_editorconfig_values);
    const buffers = self.buffer_manager.list_unordered(self.allocator) catch return;
    defer self.allocator.free(buffers);
    for (buffers) |buffer| buffer_lsp.open_pending(buffer);
}

fn find_buffer(self: *Self, file_path: []const u8) ?*Buffer {
    if (self.buffer_manager.get_buffer_for_file(file_path)) |buffer| return buffer;
    var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    return self.buffer_manager.get_buffer_for_file(project_manager.normalize_file_path(file_path, &file_path_buf));
}

pub fn get_editor_for_buffer(self: *Self, buffer: *Buffer) ?*ed.Editor {
    for (self.views.widgets.items) |*view| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p|
            if (p.editor.buffer == buffer)
                return &p.editor;
    }
    return null;
}

pub fn get_editor_for_file(self: *Self, file_path: []const u8) ?*ed.Editor {
    for (self.views.widgets.items) |*view| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p|
            if (std.mem.eql(u8, p.editor.file_path orelse continue, file_path))
                return &p.editor;
    }
    return null;
}

pub fn actor_exited(self: *Self, actor: tp.piid, ctx: command.Context) !bool {
    const id = self.completion_providers.actor_exited(self.allocator, actor) orelse return false;
    for (self.views.widgets.items) |*view| {
        const editor_widget = view.widget.get("editor") orelse continue;
        const editor = &(editor_widget.dynamic_cast(ed.EditorWidget) orelse continue).editor;
        const token = editor.completion_provider_exited(id) orelse continue;
        try self.completion_source_changed(editor, token, ctx);
    }
    return true;
}

fn completion_source_changed(self: *Self, editor: *ed.Editor, token: u32, ctx: command.Context) !void {
    if (self.get_active_editor() != editor) return editor.drop_completion(token);
    if (try editor.publish_completions(token, .empty_from(ctx)))
        try open_completions(null, ctx);
}

pub fn open_completions(style: ?@import("config").CompletionStyle, ctx: command.Context) !void {
    switch (style orelse tui.config().completion_style) {
        .palette => try tui.open_overlay(@import("mode/overlay/completion_palette.zig").Type, .empty_from(ctx)),
        .dropdown => try tui.open_overlay(@import("mode/overlay/completion_dropdown.zig").Type, .empty_from(ctx)),
    }
    tui.need_render(@src());
}

pub fn get_editor_for_completion(self: *Self, token: u32) ?*ed.Editor {
    for (self.views.widgets.items) |*view| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p|
            if (p.editor.owns_completion(token))
                return &p.editor;
    }
    return null;
}

pub fn get_view_for_file(self: *Self, file_path: []const u8) ?usize {
    for (self.views.widgets.items, 0..) |*view, n| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p|
            if (std.mem.eql(u8, p.editor.file_path orelse continue, file_path))
                return n;
    }
    if (self.buffer_manager.get_buffer_for_file(file_path)) |buffer|
        return buffer.get_last_view();
    return null;
}

pub fn get_view_for_editor(self: *Self, editor: *ed.Editor) ?usize {
    for (self.views.widgets.items, 0..) |*view, n| {
        const widget = view.widget.get("editor") orelse continue;
        if (widget.dynamic_cast(ed.EditorWidget)) |p|
            if (&p.editor == editor)
                return n;
    }
    return null;
}

pub fn get_file_for_view(self: *Self, view_: usize) ?[]const u8 {
    const view = self.views.get_at(view_) orelse return null;
    const editor = view.get("editor") orelse return null;
    return if (editor.dynamic_cast(ed.EditorWidget)) |p| p.editor.file_path else null;
}

pub fn get_active_file_path(self: *Self) ?[]const u8 {
    return if (self.get_active_editor()) |editor| editor.file_path orelse null else null;
}

pub fn get_active_buffer(self: *Self) ?*Buffer {
    return if (self.get_active_editor()) |editor| editor.buffer orelse null else null;
}

pub fn find_view_for_buffer(self: *Self, buffer_ref: Buffer.Ref) ?usize {
    for (0..self.get_view_count()) |view|
        if (self.get_editor_for_view(view)) |editor|
            if (editor.buffer) |buffer|
                if (buffer.to_ref() == buffer_ref) return view;
    return null;
}

pub fn walk(self: *Self, ctx: *anyopaque, f: Widget.WalkFn) bool {
    if (f(ctx, Widget.to(self), .begin)) return true;
    return self.mini_mode_overlay.walk(ctx, f) or self.floating_views.walk(ctx, f) or self.widgets.walk(ctx, f) or f(ctx, Widget.to(self), .end);
}

fn close_all_editors(self: *Self, ctx: command.Context) !void {
    for (self.views.widgets.items) |*view| {
        const editor = view.widget.get("editor") orelse continue;
        if (editor.dynamic_cast(ed.EditorWidget)) |p| {
            p.editor.clear_diagnostics();
            try p.editor.close_file(ctx);
        }
    }
}

fn add_and_activate_view(self: *Self, widget: Widget) !void {
    if (self.views.get_at(self.active_view)) |view| view.unfocus();
    try self.views.add(widget);
    self.active_view = self.views.widgets.items.len - 1;
    if (self.views.get_at(self.active_view)) |view| view.focus();
    _ = try self.widgets_widget.msg(.{"splits_updated"});
}

pub fn find_view_for_widget(self: *Self, w_: Widget) ?usize {
    const Ctx = struct {
        w: Widget,
        fn find(ctx_: *anyopaque, w: Widget, _: Widget.WalkEvent) bool {
            const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
            return ctx.w.ptr == w.ptr;
        }
    };
    var ctx: Ctx = .{ .w = w_ };
    for (self.views.widgets.items, 0..) |*view, n|
        if (view.widget.walk(&ctx, Ctx.find)) return n;
    return null;
}

pub fn focus_view_by_widget(self: *Self, w: Widget) tui.FocusAction {
    const n = self.find_view_for_widget(w) orelse return .notfound;
    if (n >= self.views.widgets.items.len) return .notfound;
    if (n == self.active_view) return .same;
    if (self.views.get_at(self.active_view)) |view| view.unfocus();
    self.active_view = n;
    if (self.views.get_at(self.active_view)) |view| view.focus();
    return .changed;
}

pub fn focus_view(self: *Self, n: usize) !void {
    tui.clear_keyboard_focus();
    if (n == self.active_view) return;
    if (n > self.views.widgets.items.len) return;
    if (n == self.views.widgets.items.len)
        return self.create_home_split();

    if (self.views.get_at(self.active_view)) |view| view.unfocus();
    self.active_view = n;
    if (self.views.get_at(self.active_view)) |view| view.focus();
}

fn remove_view(self: *Self, view: usize) void {
    if (self.views.widgets.items.len == 1) return; // can't delete last view
    if (view >= self.views.widgets.items.len) return;
    defer {
        _ = self.widgets_widget.msg(.{"splits_updated"}) catch {};
        tui.resize();
    }
    if (view == self.active_view) if (self.views.get_at(view)) |widget| widget.unfocus();
    self.views.delete(view);
    if (view < self.view_layer_ids.items.len) _ = self.view_layer_ids.orderedRemove(view);
    if (self.active_view >= self.views.widgets.items.len)
        self.active_view = self.views.widgets.items.len - 1;
    if (self.views.get_at(self.active_view)) |active_view| active_view.focus();

    if (self.closing_project) return;
    const buffers = self.buffer_manager.list_unordered(self.allocator) catch @panic("OOM remove_view");
    defer self.allocator.free(buffers);
    for (buffers) |buffer| if (buffer.get_last_view()) |buffer_view|
        if (buffer_view > view)
            buffer.set_last_view(buffer_view - 1);
}

fn replace_active_view(self: *Self, widget: Widget) !void {
    const n = self.active_view;
    if (self.views.get_at(n)) |view| view.unfocus();
    self.views.replace(n, widget);
    if (self.views.get_at(n)) |view| view.focus();
}

fn get_view_layer_ids(self: *Self, view: usize) ed.LayerIds {
    while (self.view_layer_ids.items.len <= view)
        self.view_layer_ids.append(self.allocator, .{
            .box = Layer.next_id(),
            .trailing = Layer.next_id(),
            .text = Layer.next_id(),
            .gutter = Layer.next_id(),
        }) catch return .{};
    return self.view_layer_ids.items[view];
}

fn open_project(self: *Self, project_dir: []const u8) !?[]const u8 {
    const project = try project_manager.open(project_dir) orelse return null;
    return self.project_view_states.get(project);
}

fn create_editor(self: *Self, now: std.Io.Timestamp) !void {
    const frame = tracy.initZone(@src(), .{ .name = "create_editor" });
    defer frame.deinit();
    command.executeName("enter_mode_default", .empty()) catch {};
    var editor_widget = try ed.create(self.allocator, self.plane, &self.buffer_manager, self.get_view_layer_ids(self.active_view), now);
    errdefer editor_widget.deinit(self.allocator);
    const editor = editor_widget.get("editor") orelse @panic("mainview editor not found");
    if (self.top_bar) |*bar| editor.subscribe(EventHandler.to_unowned(bar)) catch @panic("subscribe unsupported");
    if (self.bottom_bar) |*bar| editor.subscribe(EventHandler.to_unowned(bar)) catch @panic("subscribe unsupported");
    const event_handler = try self.allocator.create(EditorEventHandler);
    event_handler.* = .{
        .mainview = self,
        .editor_widget = editor.dynamic_cast(ed.EditorWidget) orelse @panic("dynamic_cast(ed.EditorWidget) failed"),
    };
    editor.subscribe(EventHandler.to_owned(event_handler)) catch @panic("subscribe unsupported");
    try self.replace_active_view(editor_widget);
    tui.resize();
}

const EditorEventHandler = struct {
    mainview: *Self,
    editor_widget: *ed.EditorWidget,

    pub fn deinit(self: *@This()) void {
        self.mainview.allocator.destroy(self);
    }

    pub fn receive(self: *@This(), _: tp.pid_ref, m: tp.message) tp.result {
        return handle_editor_event(self.mainview, &self.editor_widget.editor, m);
    }
};

fn toggle_logview_async(_: *Self) void {
    tp.self_pid().send(.{ "cmd", "toggle_logview" }) catch return;
}

fn toggle_inputview_async(_: *Self) void {
    tp.self_pid().send(.{ "cmd", "toggle_inputview" }) catch return;
}

fn toggle_keybindview_async(_: *Self) void {
    tp.self_pid().send(.{ "cmd", "toggle_keybindview" }) catch return;
}

fn show_file_async(_: *Self, file_path: []const u8) void {
    tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_path } }) catch return;
}

fn show_home_async(_: *Self) void {
    tp.self_pid().send(.{ "cmd", "show_home" }) catch return;
}

fn create_home(self: *Self) !void {
    tui.reset_drag_context();
    try self.replace_active_view(try home.create(self.allocator, Widget.to(self)));
    tui.resize();
    self.unblock_startup_render();
}

pub fn create_home_split(self: *Self) !void {
    tui.reset_drag_context();
    try self.add_and_activate_view(try home.create(self.allocator, Widget.to(self)));
    tui.resize();
}

pub const WriteStateError = error{
    OutOfMemory,
    Stop,
    WriteFailed,
};

pub fn write_restore_info(self: *Self) WriteStateError!void {
    const project = tp.env.get().str("project");
    const file_name = root.get_session_file_name(self.allocator, project) catch return;
    defer self.allocator.free(file_name);
    self.write_session_file(file_name) catch {};
}

fn write_session_file(self: *Self, file_name: []const u8) !void {
    const io = root.get_io();
    var file = try std.Io.Dir.createFileAbsolute(io, file_name, .{ .truncate = true });
    defer file.close(io);
    var buf: [32 + 1024]u8 = undefined;
    var file_writer = file.writer(io, &buf);
    const writer = &file_writer.interface;
    try self.write_state(writer);
    try writer.flush();
}

pub fn write_restart_session(self: *Self) WriteStateError!void {
    Vt.Manager.snapshot_alt_screens();
    self.write_restore_info() catch {};
    const handoff = root.get_restart_session_file_name(self.allocator) catch return;
    defer self.allocator.free(handoff);
    self.write_session_file(handoff) catch return;
}

pub fn write_state(self: *Self, writer: *std.Io.Writer) WriteStateError!void {
    const current_project = tp.env.get().str("project");
    try cbor.writeValue(writer, current_project);
    if (self.get_active_editor()) |editor| {
        try cbor.writeValue(writer, editor.file_path);
        editor.update_meta();
    } else {
        try cbor.writeValue(writer, null);
    }

    try tui.clipboard().write_state(writer);

    const buffer_manager = tui.get_buffer_manager() orelse @panic("tabs no buffer manager");
    try buffer_manager.write_state(writer);

    if (self.widgets.get("tabs")) |tabs_widget|
        if (tabs_widget.dynamic_cast(@import("status/tabs.zig").TabBar)) |tabs|
            try tabs.write_state(writer);

    self.lsp_info.write_state(writer) catch return error.WriteFailed;

    try tui.write_state(writer);

    self.filelists.write_state(writer) catch return error.WriteFailed;

    try self.bottom_area.write_state(writer);

    try cbor.writeArrayHeader(writer, 2);
    try cbor.writeValue(writer, self.top_bar_hidden);
    try cbor.writeValue(writer, self.bottom_bar_hidden);

    try self.info_history_.write_state(writer);
}

fn read_restore_info(self: *Self, io: std.Io, now: std.Io.Timestamp, file_name: []const u8, color_scheme: tui.RestoreColorScheme) !void {
    const file = try std.Io.Dir.openFileAbsolute(io, file_name, .{ .mode = .read_only });
    defer file.close(io);
    const stat = try file.stat(io);
    var reader_buf: [4096]u8 = undefined;
    var r = file.reader(io, &reader_buf);
    const buf = try r.interface.readAlloc(self.allocator, @intCast(stat.size));
    defer self.allocator.free(buf);
    var iter: []const u8 = buf;

    try self.extract_state(&iter, .with_project, now, color_scheme);
}

fn discard_restore_info(logger: log.Logger, file_name: []const u8, err: anyerror) void {
    if (err == error.FileNotFound) return; // no session has been saved yet
    logger.print_err(
        "session",
        "failed to restore session: {s}",
        .{@errorName(err)},
    );
    std.Io.Dir.deleteFileAbsolute(root.get_io(), file_name) catch |e|
        logger.print_err("session", "failed to delete old session state {s}: {s}", .{ file_name, @errorName(e) });
}

fn restore_state(self: *Self, state: []const u8, now: std.Io.Timestamp) !void {
    var iter = state;
    try self.extract_state(&iter, .no_project, now, .skip);
}

fn extract_state(self: *Self, iter: *[]const u8, mode: enum { no_project, with_project }, now: std.Io.Timestamp, color_scheme: tui.RestoreColorScheme) !void {
    const logger = log.logger("extract_state");
    defer logger.deinit();
    tp.trace(tp.channel.debug, .{ "mainview", "extract" });
    var project_dir: []const u8 = undefined;
    var editor_file_path: ?[]const u8 = undefined;
    var prev_len = iter.len;
    if (!try cbor.matchValue(iter, cbor.extract(&project_dir))) {
        logger.print("restore project_dir failed", .{});
        return error.MatchStoredProjectFailed;
    }

    switch (mode) {
        .with_project => {
            _ = try project_manager.open(project_dir);
            tui.rdr().set_terminal_working_directory(project_dir);
            if (self.top_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
            if (self.bottom_bar) |bar| _ = try bar.msg(.{ "PRJ", "open" });
        },
        .no_project => {},
    }

    if (!try cbor.matchValue(iter, cbor.extract(&editor_file_path))) {
        logger.print("restore editor_file_path failed", .{});
        return error.MatchFilePathFailed;
    }
    logger.print("restored editor_file_path: {s} ({d} bytes)", .{ editor_file_path orelse "(null)", prev_len - iter.len });

    prev_len = iter.len;
    try tui.clipboard().extract_state(iter);
    logger.print("restored clipboard ({d} bytes)", .{prev_len - iter.len});

    prev_len = iter.len;
    try self.buffer_manager.extract_state(iter, now);
    logger.print("restored buffer manager ({d} bytes)", .{prev_len - iter.len});

    prev_len = iter.len;
    if (self.widgets.get("tabs")) |tabs_widget|
        if (tabs_widget.dynamic_cast(@import("status/tabs.zig").TabBar)) |tabs|
            tabs.extract_state(iter) catch |e|
                logger.print_err("mainview", "failed to restore tabs: {}", .{e});
    logger.print("restored tabs ({d} bytes)", .{prev_len - iter.len});

    self.lsp_info.extract_state(iter) catch |e|
        logger.print_err("mainview", "failed to restore LSP info: {}", .{e});

    tui.extract_state(iter, color_scheme) catch |e|
        logger.print_err("mainview", "failed to restore TUI : {}", .{e});

    self.filelists.restore_state(iter) catch {};

    if (iter.len > 0) {
        const section = iter.*;
        if (cbor.skipValue(iter)) {
            if (self.panel_layout_state) |state| self.allocator.free(state);
            self.panel_layout_state = self.allocator.dupe(u8, section[0 .. section.len - iter.len]) catch null;
            tui.post_on_ui_ready(.{ "cmd", "restore_panel_layout" });
        } else |e| logger.print_err("mainview", "failed to restore panel layout: {}", .{e});
    } else if (self.filelists.count() > 0) {
        // legacy session without a panel layout section
        tui.post_on_ui_ready(.{ "cmd", "restore_filelist_tabs", .{self.filelists.legacy_panel_open} });
    }

    if (iter.len > 0)
        self.extract_bars_state(iter) catch |e|
            logger.print_err("mainview", "failed to restore bars: {}", .{e});

    if (iter.len > 0)
        self.info_history_.extract_state(iter) catch |e|
            logger.print_err("mainview", "failed to restore info view history: {}", .{e});

    const buffers = try self.buffer_manager.list_unordered(self.allocator);
    defer self.allocator.free(buffers);
    for (buffers) |buffer| if (!buffer.is_ephemeral())
        send_buffer_did_open(buffer) catch {};

    var max_last_view: usize = 0;
    for (buffers) |buffer| if (buffer.get_last_view()) |view| {
        max_last_view = @max(max_last_view, view);
    };

    for (0..max_last_view + 1) |view| {
        if (self.get_next_mru_buffer_for_view(view, .non_hidden)) |file_path|
            self.show_file_async(file_path);
    } else if (editor_file_path) |file_path|
        if (self.buffer_manager.get_buffer_for_file(file_path)) |_|
            try tp.self_pid().send(.{ "cmd", "navigate", .{ .file = file_path } });
}

fn extract_bars_state(self: *Self, iter: *[]const u8) !void {
    if (try cbor.decodeArrayHeader(iter) < 2) return error.InvalidBarsState;
    var top_bar_hidden: bool = false;
    var bottom_bar_hidden: bool = false;
    if (!try cbor.matchValue(iter, cbor.extract(&top_bar_hidden)) or
        !try cbor.matchValue(iter, cbor.extract(&bottom_bar_hidden)))
        return error.InvalidBarsState;
    self.top_bar_hidden = top_bar_hidden;
    self.bottom_bar_hidden = bottom_bar_hidden;
    self.update_bars_visibility();
    tui.resize();
}

fn send_buffer_did_open(buffer: *Buffer) !void {
    buffer_lsp.reopen(buffer);
    if (!buffer.is_ephemeral())
        project_manager.request_vcs_id(buffer.get_file_path()) catch {};
}

fn get_next_mru_buffer_for_view(self: *Self, view: usize, mode: enum { all, hidden, non_hidden }) ?[]const u8 {
    const buffers = self.buffer_manager.list_most_recently_used(self.allocator) catch return null;
    defer self.allocator.free(buffers);
    const file_path = self.get_file_for_view(view);
    for (buffers) |buffer| {
        if (file_path) |fp| if (std.mem.eql(u8, fp, buffer.get_file_path()))
            continue;
        if (switch (mode) {
            .all => false,
            .hidden => !buffer.hidden,
            .non_hidden => buffer.hidden,
        }) continue;
        if (buffer.get_last_view() != view)
            continue;
        return buffer.get_file_path();
    }
    return null;
}

fn get_next_mru_buffer(self: *Self, mode: enum { all, hidden, non_hidden }) ?[]const u8 {
    const buffers = self.buffer_manager.list_most_recently_used(self.allocator) catch return null;
    defer self.allocator.free(buffers);
    const active_file_path = self.get_active_file_path();
    for (buffers) |buffer| {
        if (active_file_path) |fp| if (std.mem.eql(u8, fp, buffer.get_file_path()))
            continue;
        if (switch (mode) {
            .all => false,
            .hidden => !buffer.hidden,
            .non_hidden => buffer.hidden,
        }) continue;
        if (buffer.get_last_view() != self.active_view)
            continue;
        return buffer.get_file_path();
    }
    for (buffers) |buffer| {
        if (active_file_path) |fp| if (std.mem.eql(u8, fp, buffer.get_file_path()))
            continue;
        if (switch (mode) {
            .all => false,
            .hidden => !buffer.hidden,
            .non_hidden => buffer.hidden,
        }) continue;
        return buffer.get_file_path();
    }
    return null;
}

const navigate_render_block_timeout_ms = 250;

fn block_navigate_render(self: *Self) void {
    if (self.navigate_render_block == null)
        self.navigate_render_block = tui.block_render(navigate_render_block_timeout_ms, "navigate");
}

fn unblock_navigate_render(self: *Self) void {
    self.unblock_startup_render();
    const block = self.navigate_render_block orelse return;
    self.navigate_render_block = null;
    tui.unblock_render(block);
}

const startup_render_block_timeout_ms = 500;

fn unblock_startup_render(self: *Self) void {
    const block = self.startup_render_block orelse return;
    self.startup_render_block = null;
    tui.unblock_render(block);
}

fn delete_all_buffers(self: *Self) void {
    self.buffer_manager.delete_all();
}

fn filelist_panel(self: *Self, list_id: FileList.Id) ?PanelArea.Found {
    return self.bottom_area.find_panel_where(filelist_view, list_id, filelist_view.is_list);
}

fn filelist_view_for(self: *Self, list_id: FileList.Id) ?*filelist_view {
    const f = self.filelist_panel(list_id) orelse return null;
    return f.panel.cast(filelist_view);
}

fn open_filelist_panel(self: *Self, list_id: FileList.Id, opts: PanelArea.OpenOptions) !*filelist_view {
    if (self.filelist_panel(list_id)) |f| {
        if (opts.activate) self.bottom_area.activate(f.panel.id) else if (opts.show) self.bottom_area.show();
        return f.panel.cast(filelist_view) orelse error.PanelNotFound;
    }
    return self.bottom_area.create_panel(filelist_view, .{ &self.filelists, list_id }, opts);
}

fn close_filelist_panel(self: *Self, list_id: FileList.Id) void {
    if (self.filelist_panel(list_id)) |f| self.bottom_area.remove(f, .if_focused);
}

fn active_filelist(self: *Self) ?*FileList {
    const flv = self.bottom_area.current_of(filelist_view) orelse return null;
    return flv.list();
}

fn show_filelist(self: *Self) !?*filelist_view {
    if (self.bottom_area.current_of(filelist_view)) |flv|
        return try self.open_filelist_panel(flv.list_id, .{});
    return self.open_filelist_panels(.{});
}

fn open_filelist_panels(self: *Self, opts: PanelArea.OpenOptions) !?*filelist_view {
    var first: ?*filelist_view = null;
    for (self.filelists.lists.items) |fl| if (!fl.is_empty()) {
        var opts_ = opts;
        opts_.activate = opts.activate and first == null;
        const flv = try self.open_filelist_panel(fl.list_id, opts_);
        if (first == null) first = flv;
    };
    return first;
}

fn hide_filelist(self: *Self) void {
    while (self.bottom_area.find_panel(filelist_view)) |f| self.bottom_area.remove(f, .never);
}

pub fn set_filelist_label(self: *Self, list_id: FileList.Id, label: []const u8) void {
    const fl = self.filelists.get(list_id) orelse return;
    fl.set_label(label) catch {};
    tui.need_render(@src());
}

pub fn show_keybind_load_failures(self: *Self, failures: []const keybind.LoadFailure) !void {
    const list_id = try self.new_filelist(.diagnostics);
    self.set_filelist_label(list_id, "Keybinding errors");
    for (failures) |failure| {
        var text_buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buf, "failed to load keybindings: {t}", .{failure.err}) catch "failed to load keybindings";
        try self.add_filelist_entry(
            list_id,
            failure.file_path,
            failure.location.line,
            failure.location.column -| 1,
            failure.location.line,
            failure.location.column -| 1,
            text,
            .Error,
            .foreground,
        );
    }
}

pub fn set_find_in_files_label(self: *Self, list_id: FileList.Id, query: []const u8) void {
    var label_buf: [256]u8 = undefined;
    self.set_filelist_label(list_id, std.fmt.bufPrint(&label_buf, "Find: {s}", .{query}) catch "Find");
}

pub fn new_filelist(self: *Self, kind: FileList.Kind) !FileList.Id {
    const fl = try self.filelists.create(kind);
    return fl.list_id;
}

const StreamInfo = struct {
    list_id: FileList.Id,
    clear_if_empty: bool = false,
    close_if_empty: bool = false,
};

pub const StreamOptions = struct {
    list_id: ?FileList.Id = null,
    title: ?[]const u8 = null,
    clear_if_empty: bool = false,
    close_if_empty: bool = false,
};

pub fn open_filelist_stream(self: *Self, kind: FileList.Kind, opts: StreamOptions) !FileList.Stream {
    const fl = if (opts.list_id) |list_id|
        self.filelists.get(list_id) orelse return error.NoFileList
    else
        try self.filelists.create(kind);

    var superseded: ?FileList.Stream = null;
    for (self.filelist_streams.keys(), self.filelist_streams.values()) |key, info|
        if (info.list_id == fl.list_id) {
            superseded = key;
            break;
        };
    if (superseded) |key| _ = self.filelist_streams.orderedRemove(key);

    if (opts.title) |title| self.set_filelist_label(fl.list_id, title);

    const stream = self.next_filelist_stream;
    self.next_filelist_stream += 1;
    try self.filelist_streams.put(self.allocator, stream, .{
        .list_id = fl.list_id,
        .clear_if_empty = opts.clear_if_empty,
        .close_if_empty = opts.close_if_empty,
    });
    self.filelists.begin_ingest(fl.list_id);
    return stream;
}

fn filelist_stream_list(self: *Self, stream: FileList.Stream) ?FileList.Id {
    if (self.filelist_streams.get(stream)) |info| return info.list_id;
    const kind = FileList.kind_for_reserved_stream(stream) orelse return null;
    const fl = self.filelists.get_or_create_singleton(kind) catch return null;
    self.filelist_streams.put(self.allocator, stream, .{ .list_id = fl.list_id }) catch return null;
    return fl.list_id;
}

fn close_filelist_stream(self: *Self, stream: FileList.Stream) void {
    const info: StreamInfo = if (self.filelist_streams.fetchOrderedRemove(stream)) |kv| kv.value else blk: {
        const list_id = self.filelist_stream_list(stream) orelse return;
        _ = self.filelist_streams.orderedRemove(stream);
        break :blk .{ .list_id = list_id };
    };
    self.end_filelist_ingest(info.list_id, info.clear_if_empty);
    const fl = self.filelists.get(info.list_id) orelse return;
    if (info.close_if_empty and fl.is_empty())
        self.close_filelist_by_id(info.list_id);
}

fn forget_filelist_streams(self: *Self, list_id: FileList.Id) void {
    while (true) {
        var found: ?FileList.Stream = null;
        for (self.filelist_streams.keys(), self.filelist_streams.values()) |key, info|
            if (info.list_id == list_id) {
                found = key;
                break;
            };
        const key = found orelse return;
        _ = self.filelist_streams.orderedRemove(key);
    }
}

fn end_filelist_ingest(self: *Self, list_id: FileList.Id, clear_if_empty: bool) void {
    self.filelists.end_ingest(list_id, clear_if_empty);
    if (self.filelist_view_for(list_id)) |flv| flv.refresh();
}

fn filelist_changed(self: *Self, list_id: FileList.Id) void {
    if (self.filelist_view_for(list_id)) |flv| flv.refresh();
    tui.need_render(@src());
}

fn close_filelist_by_id(self: *Self, list_id: FileList.Id) void {
    self.close_filelist_panel(list_id);
    if (self.filelists.get(list_id) == null) return;
    self.filelists.remove(list_id);
    self.forget_filelist_streams(list_id);
    tui.need_render(@src());
}

fn may_activate_background_filelist(self: *Self, list_id: FileList.Id) bool {
    if (!self.bottom_area.visible()) return true;
    const group = if (self.filelist_panel(list_id)) |f|
        f.group
    else
        self.bottom_area.focused_group() orelse return true;
    const active = group.active() orelse return true;
    const flv = active.cast(filelist_view) orelse return false;
    if (flv.list_id == list_id) return true;
    const fl = flv.list() orelse return false;
    return fl.is_empty();
}

fn add_filelist_entry(
    self: *Self,
    list_id: FileList.Id,
    path: []const u8,
    begin_line: usize,
    begin_pos: usize,
    end_line: usize,
    end_pos: usize,
    lines: []const u8,
    severity: ed.Diagnostic.Severity,
    stream_type: enum { background, foreground },
) tp.result {
    const activate = switch (stream_type) {
        .foreground => true,
        .background => self.may_activate_background_filelist(list_id),
    };
    const flv = self.open_filelist_panel(list_id, .{ .activate = activate }) catch |e| return tp.exit_error(e, @errorReturnTrace());
    const event = self.filelists.add_item(list_id, .{
        .path = path,
        .begin_line = @max(1, begin_line) - 1,
        .begin_pos = begin_pos,
        .end_line = @max(1, end_line) - 1,
        .end_pos = end_pos,
        .lines = lines,
        .severity = severity,
        .pos_type = .byte,
    }) catch |e| return tp.exit_error(e, @errorReturnTrace());
    flv.handle_filelist_event(event);
}

fn clear_find_in_files_results(self: *Self, list_id: FileList.Id) void {
    self.filelists.clear(list_id);
    if (self.filelist_view_for(list_id)) |flv| flv.refresh();
}

fn sync_preview(self: *Self, preview: *info_view) void {
    const buffer_manager = tui.get_buffer_manager() orelse return;
    const buffer = buffer_manager.get_buffer_for_file(preview.source orelse return) orelse return;
    const editor = if (self.get_active_editor()) |editor| if (editor.buffer == buffer) editor else null else null;
    const changed = preview.source_version != buffer.version() or preview.markdown_links() != preview_links();
    if (changed) {
        const position = preview.source_position();
        self.refresh_preview(preview, buffer) catch |e|
            return log.logger("markdown_preview").print_err("sync", "{s}: {t}", .{ buffer.get_file_path(), e });
        if (editor == null) if (position) |anchor| preview.scroll_to_source(anchor);
        tui.need_render(@src());
    }
    if (editor) |e| if (changed or !preview.scrolled_away_from_source()) {
        var anchor = preview_anchor(e, buffer);
        if (!changed) anchor.motion = .glide;
        preview.scroll_to_source(anchor);
    };
}

fn sync_preview_disk(self: *Self, preview: *info_view) void {
    const buffer_manager = tui.get_buffer_manager() orelse return;
    const buffer = buffer_manager.get_buffer_for_file(preview.source orelse return) orelse return;
    buffer_manager.reload_if_changed_on_disk(buffer) catch |e|
        return log.logger("markdown_preview").print_err("sync", "reload {s}: {t}", .{ buffer.get_file_path(), e });
    if (preview.source_version == buffer.version()) return;
    const position = preview.source_position();
    self.refresh_preview(preview, buffer) catch |e|
        return log.logger("markdown_preview").print_err("sync", "{s}: {t}", .{ buffer.get_file_path(), e });
    if (position) |anchor| preview.scroll_to_source(anchor);
    tui.need_render(@src());
}

fn open_preview_at(self: *Self, path: []const u8, anchor: ?[]const u8, position: ?info_view.SourceAnchor) !void {
    const was_hidden = !self.bottom_area.visible();
    const preview = try self.show_preview(path);
    preview.set_heading_anchor(anchor);
    if (position) |p| preview.scroll_to_source(p);
    if (self.buffer_manager.get_buffer_for_file(path)) |buffer| {
        try self.refresh_preview(preview, buffer);
        preview.resolve_heading_anchor();
    } else {
        var then: std.Io.Writer.Allocating = .init(self.allocator);
        defer then.deinit();
        try cbor.writeValue(&then.writer, .{ "cmd", "markdown_preview_loaded", .{path} });
        try self.buffer_manager.load(path, .{ .then = .{ .bytes = then.written() } });
    }
    if (was_hidden) self.bottom_area.set_maximized(true);
    tui.need_render(@src());
}

pub fn info_history_entry(self: *Self, info: *info_view) ?info_history.Entry {
    const view: info_history.View = if (info.source) |source|
        .{ .preview = source }
    else
        .{ .panel = self.info_panel_id(info) orelse return null };
    const position = info.source_position() orelse return .{ .view = view };
    return .{ .view = view, .row = position.row, .offset = position.offset };
}

pub fn info_history_record(self: *Self, from: info_history.Entry) void {
    self.info_history_.record(from) catch |e| std.log.err("info history: {t}", .{e});
}

pub fn info_jump(self: *Self, info: *info_view, direction: info_history.Direction) void {
    self.info_jump_to(info, direction) catch |e| std.log.err("info history jump: {t}", .{e});
}

fn info_jump_to(self: *Self, info: *info_view, direction: info_history.Direction) !void {
    const current = self.info_history_entry(info) orelse return;
    const target = try self.info_history_.jump(direction, current, self, info_view_exists) orelse return;
    defer target.deinit(self.allocator);
    const position: info_view.SourceAnchor = .{ .row = target.row, .offset = target.offset };
    switch (target.view) {
        .preview => |path| try self.open_preview_at(path, null, position),
        .panel => |id| {
            const f = self.bottom_area.find_by_id(id) orelse return;
            self.bottom_area.activate(id);
            (f.panel.cast(info_view) orelse return).scroll_to_source(position);
            tui.need_render(@src());
        },
    }
}

fn info_view_exists(self: *Self, view: info_history.View) bool {
    return switch (view) {
        .preview => true,
        .panel => |id| self.bottom_area.find_by_id(id) != null,
    };
}

fn info_panel_id(self: *Self, info: *info_view) ?Panel.Id {
    const f = self.bottom_area.find_panel_where(info_view, info, is_same_info_view) orelse
        self.bottom_area.find_tagged_where(info_view, info_view.preview_tag, info, is_same_info_view) orelse
        return null;
    return f.panel.id;
}

fn is_same_info_view(a: *info_view, b: *info_view) bool {
    return a == b;
}

fn show_preview(self: *Self, source: []const u8) !*info_view {
    if (self.bottom_area.find_tagged_where(info_view, info_view.preview_tag, source, info_view.is_preview_of)) |f| {
        self.bottom_area.activate(f.panel.id);
        return f.panel.cast(info_view) orelse error.PanelNotFound;
    }
    return self.bottom_area.create_panel_with(info_view, info_view.create_preview, .{source}, .{});
}

fn refresh_preview(self: *Self, preview: *info_view, buffer: *Buffer) !void {
    if (preview.source_version == buffer.version() and preview.markdown_links() == preview_links()) return;
    var content: std.Io.Writer.Allocating = .init(self.allocator);
    defer content.deinit();
    try write_buffer_as_markdown(&content.writer, buffer);
    try preview.set_markdown(content.written(), preview_links());
    preview.source_version = buffer.version();
}

fn preview_links() info_view.Links {
    return if (tui.config().markdown_preview_file_links) .locations else .markup;
}

fn preview_anchor(editor: *ed.Editor, buffer: *const Buffer) info_view.SourceAnchor {
    const fence: usize = if (is_markdown(buffer)) 0 else 1;
    return .{ .row = editor.get_primary().cursor.row + fence, .place = .center };
}

fn is_markdown(buffer: *const Buffer) bool {
    const name = buffer.file_type_name orelse return false;
    return std.mem.eql(u8, name, "markdown") or std.mem.eql(u8, name, "supermd");
}

fn write_buffer_as_markdown(writer: *std.Io.Writer, buffer: *Buffer) !void {
    const text = buffer.store_to_string_cached(buffer.root, buffer.file_eol_mode);
    if (is_markdown(buffer)) return writer.writeAll(text);
    const ft = if (buffer.file_type_name) |name| file_type_config.get(name) catch null else null;
    const lang = if (ft) |ft_| ft_.parser orelse ft_.name else null;
    try richdoc.markdown.write_code_block(writer, lang, &.{std.mem.trimEnd(u8, text, "\n")});
}

pub fn open_info_copy(self: *Self, from: *const info_view, name: []const u8) !void {
    const content = try from.dupe_content(self.allocator);
    defer info_view.free_content(self.allocator, content);
    const owned_name = try self.allocator.dupe(u8, name);
    defer self.allocator.free(owned_name);
    const info = try self.bottom_area.create_panel_with(info_view, info_view.create_info_copy, .{owned_name}, .{});
    try info.set_contents(content);
    try tp.self_pid().send(.{ "cmd", "focus_panel" });
    tui.need_render(@src());
}

pub fn show_info_panel(self: *Self) !*info_view {
    const info = try self.show_panel_view(info_view, .empty());
    self.bottom_area.set_maximized(false);
    return info;
}

pub fn set_info_content(self: *Self, kind: info_view.Kind, content: []const u8, mode: enum { replace, append }) tp.result {
    if (content.len == 0) return;
    const info = self.show_info_panel() catch |e| return tp.exit_error(e, @errorReturnTrace());
    if (mode == .replace) if (self.info_panel_id(info)) |id| self.info_history_.remove_panel(id);
    switch (mode) {
        .replace => info.set_content(kind, content) catch |e| return tp.exit_error(e, @errorReturnTrace()),
        .append => info.append_content(kind, content) catch |e| return tp.exit_error(e, @errorReturnTrace()),
    }
    tui.need_render(@src());
}

pub fn cancel_info_content(self: *Self) tp.result {
    _ = self.toggle_panel_view(info_view, .disable) catch |e| return tp.exit_error(e, @errorReturnTrace());
    tui.need_render(@src());
}

pub fn vcs_id_update(self: *Self, m: tp.message) void {
    var file_path: []const u8 = undefined;
    var vcs_id: []const u8 = undefined;

    if (m.match(.{ "PRJ", "vcs_id", tp.extract(&file_path), tp.extract(&vcs_id) }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        const vcs_id_updated = buffer.set_vcs_id(vcs_id) catch false;
        if (vcs_id_updated) {
            project_manager.request_vcs_content(file_path, vcs_id) catch {};
            project_manager.request_vcs_blame(file_path) catch {};
        }
    } else if (m.match(.{ "PRJ", "vcs_id", tp.extract(&file_path), tp.null_ }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        if (buffer.get_vcs_id() == null) return;
        buffer.clear_vcs_id();
        if (self.get_editor_for_buffer(buffer)) |editor|
            editor.vcs_content_update() catch {};
    }
}

pub fn vcs_status_update(self: *Self, m: tp.message) void {
    var repo_root: []const u8 = undefined;
    var status: VcsStatus = .{};
    if (!(m.match(.{ "vcs_status", tp.extract(&repo_root), tp.extract(&status) }) catch return)) return;
    const commit = status.commit orelse return;
    const gop = self.vcs_commits.getOrPut(self.allocator, repo_root) catch return;
    if (gop.found_existing) {
        if (std.mem.eql(u8, gop.value_ptr.*, commit)) return;
        const new_commit = self.allocator.dupe(u8, commit) catch return;
        self.allocator.free(gop.value_ptr.*);
        gop.value_ptr.* = new_commit;
        self.request_repo_vcs_ids(repo_root);
        return;
    }
    gop.key_ptr.* = self.allocator.dupe(u8, repo_root) catch {
        _ = self.vcs_commits.remove(repo_root);
        return;
    };
    gop.value_ptr.* = self.allocator.dupe(u8, commit) catch {
        const key = gop.key_ptr.*;
        _ = self.vcs_commits.remove(repo_root);
        self.allocator.free(key);
        return;
    };
}

fn request_repo_vcs_ids(self: *Self, repo_root: []const u8) void {
    const project = tp.env.get().str("project");
    const buffers = self.buffer_manager.list_unordered(self.allocator) catch return;
    defer self.allocator.free(buffers);
    for (buffers) |buffer| if (!buffer.is_ephemeral()) {
        const file_path = buffer.get_file_path();
        const abs_path = if (std.fs.path.isAbsolute(file_path))
            self.allocator.dupe(u8, file_path) catch continue
        else
            std.fs.path.join(self.allocator, &.{ project, file_path }) catch continue;
        defer self.allocator.free(abs_path);
        if (!is_in_dir(abs_path, repo_root)) continue;
        project_manager.request_vcs_id(file_path) catch {};
    };
}

fn is_in_dir(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or std.fs.path.isSep(path[dir.len]);
}

pub fn vcs_content_update(self: *Self, m: tp.message) void {
    var file_path: []const u8 = undefined;
    var vcs_id: []const u8 = undefined;
    var content: []const u8 = undefined;

    if (m.match(.{ "PRJ", "vcs_content", tp.extract(&file_path), tp.extract(&vcs_id), tp.extract(&content) }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        buffer.set_vcs_content(vcs_id, content) catch {};
    } else if (m.match(.{ "PRJ", "vcs_content", tp.extract(&file_path), tp.extract(&vcs_id), tp.null_ }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        if (self.get_editor_for_buffer(buffer)) |editor|
            editor.vcs_content_update() catch {};
    }
}

pub fn vcs_blame_update(self: *Self, m: tp.message) void {
    var file_path: []const u8 = undefined;
    var blame_info: []const u8 = undefined;
    if (m.match(.{ "PRJ", "git_blame", tp.extract(&file_path), tp.extract(&blame_info) }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        buffer.set_vcs_blame(blame_info) catch {};
    } else if (m.match(.{ "PRJ", "git_blame", tp.extract(&file_path), tp.null_ }) catch return) {
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return;
        buffer.parse_vcs_blame() catch return;
        if (self.get_editor_for_buffer(buffer)) |editor|
            editor.vcs_content_update() catch {};
    }
}

pub fn trigger_characters_update(self: *Self, m: tp.message) void {
    self.lsp_info.add_from_event(m.buf) catch return;
    self.foreach_editor(ed.Editor.update_completion_triggers);
}

const BufferKind = enum { new_file, scratch, stdin, file };
const BufferVisibility = enum { shown, hidden };

fn create_buffer_after_navigations(self: *Self, ctx: command.Context) error{ OutOfMemory, WriteFailed }!bool {
    if (self.pending_navigations == 0) return false;
    var m: std.Io.Writer.Allocating = .init(self.allocator);
    defer m.deinit();
    const args: cbor.Raw = .{ .bytes = ctx.args.buf };
    if (ctx.reply) |reply|
        try cbor.writeValue(&m.writer, .{ "cmd", "create_buffer", args, .{ "reply", reply.piid, reply.id } })
    else
        try cbor.writeValue(&m.writer, .{ "cmd", "create_buffer", args });
    const owned = try m.toOwnedSlice();
    errdefer self.allocator.free(owned);
    try self.after_navigations.append(self.allocator, owned);
    return true;
}

fn navigation_done(self: *Self) void {
    self.pending_navigations -|= 1;
    if (self.pending_navigations > 0) return;
    for (self.after_navigations.items) |m| {
        tp.self_pid().send_raw(.{ .buf = m }) catch {};
        self.allocator.free(m);
    }
    self.after_navigations.clearRetainingCapacity();
}

fn unique_buffer_name(self: *Self, name: *std.Io.Writer.Allocating, kind: BufferKind) error{WriteFailed}![]const u8 {
    var n: usize = 1;
    while (true) : (n += 1) {
        name.clearRetainingCapacity();
        switch (kind) {
            .new_file, .file => try name.writer.print("Untitled-{d}", .{n}),
            .scratch, .stdin => if (n == 1)
                try name.writer.print("*{t}*", .{kind})
            else
                try name.writer.print("*{t}-{d}*", .{ kind, n }),
        }
        if (self.buffer_manager.get_buffer_for_file(name.written()) == null) return name.written();
    }
}

fn mark_active_buffer_user_created(self: *Self) void {
    const editor = self.get_active_editor() orelse return;
    self.buffer_manager.mark_user_created(editor.buffer orelse return);
}

fn workspace_edit_done(_: *Self, reply: []const u8, result: project_manager.ApplyEditResult, file_path: []const u8, reason: []const u8) void {
    if (reply.len == 0 or (cbor.match(reply, cbor.null_) catch false)) return;
    var remote: command.Reply = undefined;
    if (cbor.match(reply, .{ "remote_reply", cbor.extract(&remote.piid), cbor.extract(&remote.id) }) catch false) {
        _ = switch (result) {
            .applied => remote.send("ok"),
            .failed => blk: {
                var buf: [std.fs.max_path_bytes + 256]u8 = undefined;
                const text = if (file_path.len > 0)
                    std.fmt.bufPrint(&buf, "failed to apply edit to {s}: {s}", .{ file_path, reason }) catch reason
                else
                    std.fmt.bufPrint(&buf, "failed to apply edit: {s}", .{reason}) catch reason;
                break :blk remote.send(.{ "error", .{ "exit", text } });
            },
        };
        return;
    }
    project_manager.workspace_edit_done(.{ .bytes = reply }, result, reason) catch |e|
        std.log.err("workspace_edit_done failed: {t}", .{e});
}

const WorkspaceEditStep = enum { start, loaded, confirmed, missing, file, dir, done, skipped, ask_file, ask_dir };

// the entries of a workspace edit that are still to do, to run apply_workspace_edit again later
const WorkspaceEditResume = struct {
    files: usize,
    bytes: []const u8,
    reply: []const u8,

    fn reply_value(self: WorkspaceEditResume) ?cbor.Raw {
        return if (self.reply.len > 0) .{ .bytes = self.reply } else null;
    }

    fn write(self: WorkspaceEditResume, writer: *std.Io.Writer, step: WorkspaceEditStep) !void {
        const Remaining = struct {
            files: usize,
            bytes: []const u8,
            pub fn cborEncode(remaining: @This(), writer_: *std.Io.Writer) std.Io.Writer.Error!void {
                try cbor.writeArrayHeader(writer_, remaining.files);
                try writer_.writeAll(remaining.bytes);
            }
        };
        try cbor.writeValue(writer, .{ "cmd", "apply_workspace_edit", .{
            Remaining{ .files = self.files, .bytes = self.bytes },
            self.reply_value(),
            step,
        } });
    }
};

fn load_for_workspace_edit(self: *Self, file_path: []const u8, resume_: WorkspaceEditResume) command.Result {
    var then: std.Io.Writer.Allocating = .init(self.allocator);
    defer then.deinit();
    try resume_.write(&then.writer, .loaded);

    var on_error: std.Io.Writer.Allocating = .init(self.allocator);
    defer on_error.deinit();
    try cbor.writeValue(&on_error.writer, .{ "cmd", "apply_workspace_edit_load_failed", .{ file_path, resume_.reply_value() } });

    return self.buffer_manager.load(file_path, .{
        .then = .{ .bytes = then.written() },
        .on_error = .{ .bytes = on_error.written() },
    });
}

fn set_edit_set_applier(self: *Self) void {
    self.buffer_manager.edit_set_applier = .{ .ctx = self, .apply = struct {
        fn apply(ctx: *anyopaque, buffer: *Buffer, edit_set: []const u8, now: std.Io.Timestamp) anyerror!void {
            const self_: *Self = @ptrCast(@alignCast(ctx));
            return self_.apply_text_edits_to_buffer(buffer, edit_set, now);
        }
    }.apply };
}

fn set_save_all_hook(self: *Self) void {
    self.buffer_manager.set_save_all_hook(.{ .ctx = self, .prepare = struct {
        fn prepare(ctx: *anyopaque, buffer: *Buffer) void {
            const self_: *Self = @ptrCast(@alignCast(ctx));
            const editor = self_.get_editor_for_buffer(buffer) orelse return;
            editor.apply_save_transform(buffer) catch |e| std.log.err("save transform {s}: {t}", .{ buffer.get_file_path(), e });
        }
    }.prepare });
}

fn set_shown_hook(self: *Self) void {
    self.buffer_manager.set_shown_hook(.{ .ctx = self, .shown = struct {
        fn shown(_: *anyopaque, abs_path: []const u8) void {
            project_manager.file_open(abs_path) catch {};
        }
    }.shown, .hidden = struct {
        fn hidden(_: *anyopaque, abs_path: []const u8) void {
            project_manager.file_close(abs_path) catch {};
            tui.forget_editorconfig_values(abs_path);
        }
    }.hidden });
}

fn apply_text_edits_to_buffer(self: *Self, buffer: *Buffer, text_edits: []const u8, now: std.Io.Timestamp) !void {
    try if (self.get_editor_for_buffer(buffer)) |editor|
        editor.apply_buffer_text_edits(.{ .bytes = text_edits }, now)
    else
        ed.apply_text_edits_to_buffer(self.allocator, buffer, .{ .bytes = text_edits }, self.plane.metrics(tui.config().tab_width), now);
    // the language server must see the edit before a command that follows it
    buffer_lsp.sync(buffer) catch {};
}

pub const FileOperation = struct {
    kind: project_manager.FileOperation,
    path: []const u8,
    to_path: []const u8 = "",
    conflict: project_manager.FileConflict,
    scope: project_manager.FileScope = .file,
};

pub const FileOperationOptions = struct {
    confirmed: bool = false,
};

pub fn apply_single_file_operation(allocator: std.mem.Allocator, op: FileOperation, options: FileOperationOptions) command.Result {
    var args: std.Io.Writer.Allocating = .init(allocator);
    defer args.deinit();
    const edit = .{.{ op.kind, op.path, op.to_path, op.conflict, op.scope }};
    if (options.confirmed)
        try cbor.writeValue(&args.writer, .{ edit, null, WorkspaceEditStep.confirmed })
    else
        try cbor.writeValue(&args.writer, .{edit});
    try command.executeName("apply_workspace_edit", .init(.{ .buf = args.written() }));
}

fn open_buffer_for_file(self: *Self, file_path: []const u8) ?*Buffer {
    const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse return null;
    return if (buffer.is_hidden()) null else buffer;
}

// the path of a buffer after dir_or_file is renamed to to_path, or null if the rename does not affect it
fn renamed_path(buf: []u8, buffer_path: []const u8, dir_or_file: []const u8, to_path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, buffer_path, dir_or_file)) return to_path;
    if (buffer_path.len <= dir_or_file.len or !std.mem.startsWith(u8, buffer_path, dir_or_file)) return null;
    if (buffer_path[dir_or_file.len] != std.fs.path.sep) return null;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ to_path, buffer_path[dir_or_file.len..] }) catch null;
}

fn discard_buffer(self: *Self, buffer: *Buffer) command.Result {
    if (self.get_editor_for_buffer(buffer)) |editor|
        try editor.close_editor();
    buffer_lsp.close(buffer);
    if (buffer.file_state == .deleted_on_disk) project_manager.file_deleted(buffer.get_file_path()) catch {};
    self.buffer_manager.delete_buffer(buffer);
}

const FileOperationResult = enum { done, pending };

fn apply_file_operation(self: *Self, op: FileOperation, step: WorkspaceEditStep, resume_: WorkspaceEditResume, ctx: command.Context) !FileOperationResult {
    const reply = resume_.reply;
    if (step == .skipped) return .done;
    switch (op.kind) {
        .create => {
            if (step != .loaded and self.buffer_manager.needs_load(op.path)) {
                try self.load_for_workspace_edit(op.path, resume_);
                return .pending;
            }
            if (self.buffer_manager.get_buffer_for_file(op.path)) |known| {
                if (known.file_exists or known.file_state == .deleted_on_disk or (step != .loaded and !known.is_hidden())) switch (op.conflict) {
                    .overwrite => {},
                    .fail, .ignore => {
                        if (step == .loaded) self.buffer_manager.delete_buffer(known);
                        return if (op.conflict == .ignore) .done else self.file_operation_failed(op.path, "file exists", reply);
                    },
                };
            }
            const buffer = try self.buffer_manager.open_file(op.path, ctx.now);
            if (!buffer.file_exists) buffer.mark_dirty();
            if (op.conflict == .overwrite) {
                var buf: [64]u8 = undefined;
                var delete_all: std.Io.Writer = .fixed(&buf);
                try EditSet.write(&delete_all, &.{.{ .begin = .{}, .end = .{ .row = buffer.root.lines() }, .text = "" }}, .{});
                self.apply_text_edits_to_buffer(buffer, delete_all.buffered(), ctx.now) catch |e|
                    return self.file_operation_failed(op.path, @errorName(e), reply);
            }
            buffer_lsp.open(buffer);
        },
        .rename => {
            const buffers = try self.buffer_manager.list_unordered(self.allocator);
            defer self.allocator.free(buffers);
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const target = self.open_buffer_for_file(op.to_path);
            if (target) |buffer| switch (op.conflict) {
                .fail => return self.file_operation_failed(op.to_path, "file exists", reply),
                .ignore => return .done,
                .overwrite => if (buffer.is_dirty())
                    return self.file_operation_failed(op.to_path, "file has unsaved changes", reply),
            };
            switch (step) {
                .done => {},
                .missing => for (buffers) |buffer| {
                    if (renamed_path(&path_buf, buffer.get_file_path(), op.path, op.to_path)) |_| break;
                } else return self.file_operation_failed(op.path, "file does not exist", reply),
                else => return self.request_file_operation(.rename, op, resume_),
            }
            if (target) |buffer| try self.discard_buffer(buffer);
            if (self.buffer_manager.get_buffer_for_file(op.to_path)) |hidden| self.buffer_manager.delete_buffer(hidden);
            for (buffers) |buffer| {
                if (buffer == target) continue;
                const new_path = renamed_path(&path_buf, buffer.get_file_path(), op.path, op.to_path) orelse continue;
                const was_open = buffer.lsp_state != .closed;
                buffer_lsp.close(buffer);
                self.buffer_manager.rename_buffer(buffer, new_path) catch |e|
                    return self.file_operation_failed(op.to_path, @errorName(e), reply);
                if (was_open) buffer_lsp.open(buffer);
            }
            _ = self.widgets_widget.msg(.{"splits_updated"}) catch {};
            tui.need_render(@src());
        },
        .delete => {
            if (step == .done) {
                tui.need_render(@src());
                return .done;
            }
            const buffers = try self.buffer_manager.list_unordered(self.allocator);
            defer self.allocator.free(buffers);
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var affected: usize = 0;
            var unsaved = false;
            for (buffers) |buffer| {
                if (renamed_path(&path_buf, buffer.get_file_path(), op.path, op.path) == null) continue;
                if (buffer.is_dirty()) {
                    if (op.conflict != .overwrite)
                        return self.file_operation_failed(buffer.get_file_path(), "file has unsaved changes", reply);
                    unsaved = true;
                }
                affected += 1;
            }
            const directory = step == .dir or step == .ask_dir;
            switch (step) {
                .missing, .file, .dir, .ask_file, .ask_dir => {
                    if (!unsaved and (step == .file or step == .dir))
                        return self.request_vcs_file_state(step, op, resume_);
                    if (step == .missing and affected == 0) return switch (op.conflict) {
                        .ignore => .done,
                        .fail, .overwrite => self.file_operation_failed(op.path, "file does not exist", reply),
                    };
                    var message_buf: [std.fs.max_path_bytes + 128]u8 = undefined;
                    var confirmed: std.Io.Writer.Allocating = .init(self.allocator);
                    defer confirmed.deinit();
                    try resume_.write(&confirmed.writer, .confirmed);
                    var cancelled: std.Io.Writer.Allocating = .init(self.allocator);
                    defer cancelled.deinit();
                    try cbor.writeValue(&cancelled.writer, .{ "cmd", "apply_workspace_edit_cancelled", .{resume_.reply_value()} });
                    try tui.open_confirm(.{
                        .message = std.fmt.bufPrint(&message_buf, "Delete {s}{s}?\n{s}", .{
                            if (directory) "directory" else "file",
                            if (unsaved) " with unsaved changes" else "",
                            op.path,
                        }) catch op.path,
                        .choices = &.{.{
                            .label = if (directory and op.scope == .recursive) "Delete with all content" else "Delete",
                            .action = .{ .bytes = confirmed.written() },
                            .severity = .err,
                        }},
                        .on_cancel = .{ .bytes = cancelled.written() },
                    });
                    return .pending;
                },
                .confirmed => {
                    for (buffers) |buffer| {
                        if (renamed_path(&path_buf, buffer.get_file_path(), op.path, op.path) == null) continue;
                        try self.discard_buffer(buffer);
                    }
                    return self.request_file_operation(.delete, op, resume_);
                },
                else => return self.request_file_operation(.probe, op, resume_),
            }
        },
    }
    return .done;
}

const FileOperationRequest = struct {
    op: enum { probe, rename, delete, vcs_file, vcs_dir },
    path: []const u8,
    files: usize,
    bytes: []const u8,
    reply: []const u8,

    fn init(allocator: std.mem.Allocator, path: []const u8, resume_: WorkspaceEditResume) !FileOperationRequest {
        const path_ = try allocator.dupe(u8, path);
        errdefer allocator.free(path_);
        const bytes = try allocator.dupe(u8, resume_.bytes);
        errdefer allocator.free(bytes);
        const reply = try allocator.dupe(u8, resume_.reply);
        errdefer allocator.free(reply);
        return .{ .op = .probe, .path = path_, .files = resume_.files, .bytes = bytes, .reply = reply };
    }

    fn deinit(self: FileOperationRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.bytes);
        allocator.free(self.reply);
    }

    fn resume_edit(self: FileOperationRequest) WorkspaceEditResume {
        return .{ .files = self.files, .bytes = self.bytes, .reply = self.reply };
    }

    fn step(self: FileOperationRequest, result: FileStore.FileOpResult) WorkspaceEditStep {
        return switch (result) {
            .missing => if (self.op == .delete) .done else .missing,
            .file => .file,
            .dir => .dir,
            .done => .done,
            .skipped => .skipped,
        };
    }
};

fn request_vcs_file_state(self: *Self, step: WorkspaceEditStep, op: FileOperation, resume_: WorkspaceEditResume) !FileOperationResult {
    var request: FileOperationRequest = try .init(self.allocator, op.path, resume_);
    errdefer request.deinit(self.allocator);
    request.op = if (step == .dir) .vcs_dir else .vcs_file;
    try self.file_operations.ensureUnusedCapacity(self.allocator, 1);
    const id = self.buffer_manager.new_request_id();
    self.file_operations.putAssumeCapacity(id, request);
    project_manager.request_vcs_file_state(id, op.path) catch
        self.resume_file_operation(id, if (step == .dir) .ask_dir else .ask_file) catch {};
    return .pending;
}

pub fn receive_vcs_file_state(self: *Self, m: tp.message) error{Exit}!void {
    var id: usize = 0;
    var state: project_manager.VcsFileState = undefined;
    if (!try m.match(.{ "PRJ", "vcs_file_state", tp.extract(&id), tp.extract(&state) })) return;
    const request = self.file_operations.get(id) orelse return;
    return self.resume_file_operation(id, switch (state) {
        .clean => .confirmed,
        .unversioned, .modified => if (request.op == .vcs_dir) .ask_dir else .ask_file,
    });
}

fn resume_file_operation(self: *Self, id: usize, step: WorkspaceEditStep) error{Exit}!void {
    const kv = self.file_operations.fetchRemove(id) orelse return;
    defer kv.value.deinit(self.allocator);
    var buf: std.Io.Writer.Allocating = .init(self.allocator);
    defer buf.deinit();
    kv.value.resume_edit().write(&buf.writer, step) catch |e| return tp.exit_error(e, @errorReturnTrace());
    try tp.self_pid().send_raw(.{ .buf = buf.written() });
}

fn request_file_operation(self: *Self, file_op: FileStore.FileOp, op: FileOperation, resume_: WorkspaceEditResume) !FileOperationResult {
    var request: FileOperationRequest = try .init(self.allocator, op.path, resume_);
    request.op = switch (file_op) {
        .probe => .probe,
        .rename => .rename,
        .delete => .delete,
    };
    errdefer request.deinit(self.allocator);
    try self.file_operations.ensureUnusedCapacity(self.allocator, 1);
    const id = self.buffer_manager.file_op(file_op, op.path, if (file_op == .rename) op.to_path else "", op.conflict, op.scope) catch |e| {
        request.deinit(self.allocator);
        return self.file_operation_failed(op.path, @errorName(e), resume_.reply);
    };
    self.file_operations.putAssumeCapacity(id, request);
    return .pending;
}

pub fn receive_file_operation(self: *Self, m: tp.message) error{Exit}!bool {
    var id: usize = 0;
    var result: FileStore.FileOpResult = undefined;
    var reason: []const u8 = undefined;
    if (try m.match(.{ "FS", "file_op", tp.extract(&id), tp.extract(&result) })) {
        const request = self.file_operations.get(id) orelse return true;
        try self.resume_file_operation(id, request.step(result));
        return true;
    } else if (try m.match(.{ "FS", "error", tp.extract(&id), "file_op", tp.extract(&reason) })) {
        const kv = self.file_operations.fetchRemove(id) orelse return true;
        defer kv.value.deinit(self.allocator);
        const text = if (std.mem.eql(u8, reason, "PathAlreadyExists"))
            "file exists"
        else if (std.mem.eql(u8, reason, "DirNotEmpty"))
            "directory is not empty"
        else
            reason;
        self.workspace_edit_failed(kv.value.path, &.{}, text, kv.value.reply) catch |e| return tp.exit_error(e, @errorReturnTrace());
        return true;
    }
    return false;
}

fn file_operation_failed(self: *Self, file_path: []const u8, reason: []const u8, reply: []const u8) !FileOperationResult {
    try self.workspace_edit_failed(file_path, &.{}, reason, reply);
    return .pending;
}

fn workspace_edit_failed(self: *Self, file_path: []const u8, text_edits_: []const u8, reason: []const u8, reply: []const u8) command.Result {
    var sel: ed.Selection = .{};
    if (text_edits_.len > 0) if (EditSet.Iterator.init(.{ .bytes = text_edits_ })) |iter_| {
        var iter = iter_;
        if (iter.next() catch null) |edit| sel = .{
            .begin = .{ .row = edit.begin.row, .col = edit.begin.pos },
            .end = .{ .row = edit.end.row, .col = edit.end.pos },
        };
    } else |_| {};
    var text_buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf, "failed to apply edit: {s}", .{reason}) catch reason;
    const list = try self.filelists.get_or_create_singleton(.references);
    try self.add_filelist_entry(
        list.list_id,
        file_path,
        sel.begin.row + 1,
        sel.begin.col,
        sel.end.row + 1,
        sel.end.col,
        text,
        .Error,
        .foreground,
    );
    self.workspace_edit_done(reply, .failed, file_path, reason);
}

pub fn completion_resolve_provider_update(self: *Self, m: tp.message) void {
    self.lsp_info.set_resolve_provider_from_event(m.buf) catch return;
}

pub fn lsp_restarted(self: *Self, m: tp.message) void {
    var project_name: []const u8 = undefined;
    var lsp_cmd: []const u8 = undefined;
    if (!(m.match(.{ "PRJ", "lsp_restarted", tp.extract(&project_name), tp.extract(&lsp_cmd) }) catch false)) return;

    const logger = log.logger("lsp");
    defer logger.deinit();

    const buffers = self.buffer_manager.list_unordered(self.allocator) catch return;
    defer self.allocator.free(buffers);
    var count: usize = 0;
    for (buffers) |buffer| {
        if (buffer.is_ephemeral()) continue;
        const ft_name = buffer.file_type_name orelse continue;
        const ft = (file_type_config.get(ft_name) catch continue) orelse continue;
        const lsp = ft.language_server orelse continue;
        if (lsp.len == 0) continue;
        if (!std.mem.eql(u8, lsp[0], lsp_cmd)) continue;
        send_buffer_did_open(buffer) catch {};
        count += 1;
    }
    logger.print("'{s}' restarted in {s}; re-opened {d} buffer(s)", .{ lsp_cmd, project_name, count });
}
