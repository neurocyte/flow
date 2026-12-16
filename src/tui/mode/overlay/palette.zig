const std = @import("std");
const tp = @import("thespian");
const log = @import("log");
const cbor = @import("cbor");
const fuzzig = @import("fuzzig");

const Plane = @import("renderer").Plane;
const input = @import("input");
const keybind = @import("keybind");
const command = @import("command");
const MouseEvent = @import("MouseEvent");
const EventHandler = @import("EventHandler");

const tui = @import("../../tui.zig");
const Button = @import("../../Button.zig");
const InputBox = @import("../../InputBox.zig");
const Widget = @import("../../Widget.zig");
const scrollbar_v = @import("../../scrollbar_v.zig");
const ModalBackground = @import("../../ModalBackground.zig");

pub const renderer = @import("renderer");
const Scroller = @import("../../Scroller.zig");
const ListBox = @import("../../ListBox.zig");

const max_list_box_width = 80;
const default_widget_type: Widget.Type = .palette;

pub const Placement = enum {
    top_center,
    top_left,
    top_right,
    bottom_right,
    center,
    primary_cursor,
    panel,

    fn from_config(conf: @import("config").PalettePlacement) Placement {
        return switch (conf) {
            .top_center => .top_center,
            .top_left => .top_left,
            .top_right => .top_right,
            .bottom_right => .bottom_right,
            .center => .center,
        };
    }
};

pub fn Create(options: type) type {
    return struct {
        allocator: std.mem.Allocator,
        modal: *ModalBackground.State(*Self),
        list_box_layer: *tui.WidgetLayerBox,
        list_box: *ListBox.State(*Self),
        mode: keybind.Mode,
        inputbox: *InputBox.State(*Self),
        logger: log.Logger,
        longest: usize = 0,
        commands: command.Collection(cmds) = undefined,
        entries: std.ArrayList(Entry) = undefined,
        longest_hint: usize = 0,
        initial_selected: ?usize = null,
        placement: Placement,
        quick_activate_enabled: bool = true,
        activate: ActivateMode = .normal,
        preview: ActivateMode = .normal,

        items: usize = 0,
        view_rows: usize,
        view_pos: usize = 0,
        total_items: usize = 0,
        scroller: Scroller = .{ .pixel_offsets = true },
        selected: ?usize = null,
        last_updated: ?usize = null,
        matches: std.ArrayList(Match) = .empty,

        value: ValueType = if (@hasDecl(options, "defaultValue")) options.defaultValue else {},

        const Entry = options.Entry;
        const Self = @This();
        const ValueType = if (@hasDecl(options, "ValueType")) options.ValueType else void;
        const widget_type: Widget.Type = if (@hasDecl(options, "widget_type")) options.widget_type else default_widget_type;
        const async_query = @hasDecl(options, "query");
        const preserve_entry_order = @hasDecl(options, "preserve_entry_order") and options.preserve_entry_order;
        const has_compare_entries = @hasDecl(options, "compare_entries");
        const has_score_bonus = @hasDecl(options, "score_bonus");
        const has_activate_query = @hasDecl(options, "activate_query");
        const has_skip_entry = @hasDecl(options, "skip_entry");
        // Opt-in: filter_entry replaces fuzzy matching and keeps order.
        const has_filter_entry = @hasDecl(options, "filter_entry");
        // prepare_filter runs first and gives filter_entry the query.
        const has_prepare_filter = @hasDecl(options, "prepare_filter");
        // Opt-in: reuse_matches refilters in place and expects a subset.
        const has_reuse_matches = @hasDecl(options, "reuse_matches");
        // Opt-in: longest_width replaces label widths, required without labels.
        const has_longest_width = @hasDecl(options, "longest_width");
        const has_insert = @hasDecl(options, "insert");
        const has_is_selectable = @hasDecl(options, "is_selectable");
        const no_query = @hasDecl(options, "no_query") and options.no_query;

        // Custom filters have no positions, so matches only need the entry.
        const Match = if (has_filter_entry)
            struct { entry: *Entry }
        else
            struct { entry: *Entry, positions: ?[]const usize };

        fn make_match(entry: *Entry, positions: ?[]const usize) Match {
            return if (has_filter_entry)
                .{ .entry = entry }
            else
                .{ .entry = entry, .positions = positions };
        }

        fn match_positions(match: Match) ?[]const usize {
            return if (has_filter_entry) null else match.positions;
        }

        pub const ListBoxType = ListBox.Options(*Self).ListBoxType;
        pub const ButtonType = ListBoxType.ButtonType;
        pub const Pos = Widget.Pos;

        pub const ActivateMode = enum {
            normal,
            alternate,
        };

        pub fn create(allocator: std.mem.Allocator) !tui.Mode {
            return create_with_args(allocator, .empty());
        }

        pub fn create_with_args(allocator: std.mem.Allocator, ctx: command.Context) !tui.Mode {
            const mv = tui.mainview() orelse return error.NotFound;
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const list_box_layer = try tui.WidgetLayerBox.create(allocator, tui.plane(), .{ .name = "palette.layer" });
            list_box_layer.blend = .src_over_blur;
            list_box_layer.alpha = tui.palette_opacity();
            list_box_layer.radius = 8;
            list_box_layer.corners = .bottom;
            list_box_layer.shadow = .{};
            errdefer list_box_layer.deinit(allocator);
            const list_box = try ListBox.create(*Self, allocator, list_box_layer.inner_plane(), .{
                .ctx = self,
                .style = widget_type,
                .on_render = if (@hasDecl(options, "on_render_list_box")) options.on_render_list_box else on_render_list_box,
                .after_resize = after_resize_list_box,
                .on_scroll = if (async_query) EventHandler.bind(self, Self.on_scroll) else null,
                .on_mouse = if (async_query) null else on_list_mouse,
                .pixel_scroll = !async_query,
                .submit_in_parent = true,
                .select_on_click = true,
            });
            list_box_layer.set(list_box.container_widget);
            const inputbox_widget = try InputBox.create(*Self, allocator, list_box.list.parent, .{
                .ctx = self,
                .label = options.label,
                .padding = 2,
                .icon = if (@hasDecl(options, "icon")) options.icon else null,
                .on_render = if (no_query) on_render_inputbox_no_query else InputBox.Options(*Self).on_render_default,
            });
            const inputbox = (list_box.add_header(inputbox_widget) catch |e| {
                inputbox_widget.deinit(allocator);
                return e;
            }).dynamic_cast(InputBox.State(*Self)) orelse unreachable;
            const modal = try ModalBackground.create(*Self, allocator, tui.mainview_widget(), .{
                .ctx = self,
                .on_click = mouse_palette_menu_cancel,
                .on_click4 = mouse_modal_scroll_up,
                .on_click5 = mouse_modal_scroll_down,
                .effect = if (@hasDecl(options, "modal_dim") and !options.modal_dim) .none else .dim,
            });
            errdefer modal.deinit(allocator);
            var mode = try keybind.mode(if (@hasDecl(options, "keybind_mode")) options.keybind_mode else "overlay/palette", allocator, .{
                .insert_command = "overlay_insert_bytes",
            });
            errdefer mode.deinit();
            const logger = log.logger(@typeName(Self));
            errdefer logger.deinit();
            self.* = .{
                .allocator = allocator,
                .modal = modal,
                .list_box_layer = list_box_layer,
                .list_box = list_box,
                .logger = logger,
                .inputbox = inputbox,
                .view_rows = get_view_rows(tui.screen()),
                .entries = .empty,
                .mode = mode,
                .placement = if (@hasDecl(options, "placement"))
                    options.placement
                else if (@hasDecl(options, "placement_config"))
                    Placement.from_config(@field(tui.config(), options.placement_config))
                else
                    Placement.from_config(tui.config().palette_placement),
            };
            try self.commands.init(self);
            errdefer self.commands.deinit();
            errdefer tui.message_filters().remove_ptr(self);
            self.mode.event_handler = EventHandler.to_owned(self);
            self.mode.name = options.name;
            self.list_box_layer.ctx = self;
            self.list_box_layer.prepare_resize = prepare_resize_layer;
            if (!async_query) {
                self.list_box_layer.before_update = before_update_layer;
                self.list_box_layer.after_submit = after_submit_layer;
                try self.scroller.attach_scrollbar(allocator, self.list_box.container, self.list_box.container.plane);
            }
            if (self.get_scrollbar()) |scrollbar| scrollbar.style_factory = scrollbar_style;
            errdefer self.entries.deinit(self.allocator);
            self.longest_hint = if (@hasDecl(options, "load_entries_with_args"))
                try options.load_entries_with_args(self, ctx)
            else
                try options.load_entries(self);
            errdefer if (@hasDecl(options, "deinit")) options.deinit(self);
            if (@hasDecl(options, "restore_state"))
                options.restore_state(self) catch {};
            if (@hasDecl(options, "initial_query")) blk: {
                const initial_query = options.initial_query(self, self.allocator) catch break :blk;
                defer self.allocator.free(initial_query);
                try self.inputbox.mini_editor.buffer.set_text(initial_query);
            }
            self.inputbox.mini_editor.on_change = .bind(self, on_input_change);
            try self.start_query(0);
            if (async_query) self.refresh_layout();
            try mv.floating_views.widgets.ensureUnusedCapacity(mv.floating_views.allocator, 2);
            try mv.floating_views.add(self.modal.widget());
            try mv.floating_views.add(self.list_box_layer.widget());
            return self.mode;
        }

        pub fn deinit(self: *Self) void {
            self.commands.deinit();
            if (@hasDecl(options, "deinit"))
                options.deinit(self);
            self.clear_matches();
            self.matches.deinit(self.allocator);
            self.scroller.deinit();
            self.entries.deinit(self.allocator);
            tui.message_filters().remove_ptr(self);
            if (tui.mainview()) |mv| {
                mv.floating_views.remove(self.list_box_layer.widget());
                mv.floating_views.remove(self.modal.widget());
            }
            self.logger.deinit();
            self.allocator.destroy(self);
        }

        fn get_scrollbar(self: *Self) ?*scrollbar_v {
            return if (async_query) self.list_box.scrollbar else self.scroller.scrollbar;
        }

        fn scrollbar_style(sb: *scrollbar_v, theme: *const Widget.Theme) Widget.Theme.Style {
            return if (sb.active)
                .{ .fg = theme.scrollbar_active.fg, .bg = theme.editor_widget.bg }
            else if (sb.hover)
                .{ .fg = theme.scrollbar_hover.fg, .bg = theme.editor_widget.bg }
            else
                .{ .fg = theme.scrollbar.fg, .bg = theme.editor_widget.bg };
        }

        fn on_render_list_box(_: *Self, button: *ButtonType, theme: *const Widget.Theme, selected: bool) bool {
            const style_base = theme.editor_widget;
            const style_label = if (button.active) theme.editor_cursor else if (button.hover or selected) theme.editor_selection else theme.editor_widget;
            const style_hint = if (tui.find_scope_style(theme, "entity.name")) |sty| sty.style else style_label;
            button.plane.set_base_style(style_base);
            button.plane.erase();
            button.plane.home();
            button.plane.set_style(style_label);
            if (button.active or button.hover or selected) {
                button.plane.fill(" ");
                button.plane.home();
            }
            var label: []const u8 = undefined;
            var hint: []const u8 = undefined;
            var iter = button.opts.label; // label contains cbor, first the file name, then multiple match indexes
            if (!(cbor.matchString(&iter, &label) catch false))
                label = "#ERROR#";
            if (!(cbor.matchString(&iter, &hint) catch false))
                hint = "";
            button.plane.set_style(style_hint);
            tui.render_pointer(&button.plane, selected);
            button.plane.set_style(style_label);
            _ = button.plane.print("{s} ", .{label}) catch {};
            button.plane.set_style(style_hint);
            _ = button.plane.print_aligned_right(0, "{s} ", .{hint}) catch {};
            var index: usize = 0;
            var len = cbor.decodeArrayHeader(&iter) catch return false;
            while (len > 0) : (len -= 1) {
                if (cbor.matchValue(&iter, cbor.extract(&index)) catch break) {
                    tui.render_match_cell(&button.plane, 0, index + 2, theme) catch break;
                } else break;
            }
            return false;
        }

        fn on_render_inputbox_no_query(_: *Self, inputbox: *InputBox.State(*Self), theme: *const Widget.Theme) bool {
            const plane = &inputbox.plane;
            plane.set_base_style(theme.editor_widget);
            plane.erase();
            plane.home();
            plane.set_style(theme.input);
            plane.fill(" ");
            if (inputbox.hint.items.len > 0) {
                plane.set_style(theme.input_placeholder);
                _ = plane.print_aligned_right(0, "{s} ", .{inputbox.hint.items}) catch {};
                plane.set_style(theme.input);
            }
            plane.cursor_move_yx(0, inputbox.opts.padding);
            _ = plane.print("{s}{s} ", .{ inputbox.mini_editor.prefix.items, inputbox.label.items }) catch {};
            return false;
        }

        fn prepare_resize_layer(ctx_: ?*anyopaque, _: *tui.WidgetLayerBox, _: Widget.Box) Widget.Box {
            const self: *Self = @ptrCast(@alignCast(ctx_.?));
            const padding = tui.get_widget_style(widget_type).padding;
            return self.prepare_resize(padding).from_client_box(padding);
        }

        fn prepare_resize(self: *Self, padding: Widget.Style.Margin) Widget.Box {
            const screen = tui.screen();
            const w = self.prepare_width(screen);
            return switch (self.placement) {
                .top_center => self.prepare_resize_top_center(screen, w),
                .top_left => self.prepare_resize_top_left(screen, w),
                .top_right => self.prepare_resize_top_right(screen, w, padding),
                .bottom_right => self.prepare_resize_bottom_right(screen, w, padding),
                .center => self.prepare_resize_center(screen, w),
                .primary_cursor => self.prepare_resize_primary_cursor(screen, w, padding),
                .panel => self.prepare_resize_panel(screen, w, padding),
            };
        }

        fn prepare_width(self: *Self, screen: Widget.Box) usize {
            return @min(screen.w -| 2, @max(@min(self.longest + 3, max_list_box_width) + 2 + self.longest_hint, options.label.len + 2));
        }

        fn prepare_resize_at_x(self: *Self, screen: Widget.Box, w: usize, x: usize) Widget.Box {
            return self.prepare_resize_at_y_x(screen, w, 0, x);
        }

        fn prepare_resize_at_y_x(self: *Self, screen: Widget.Box, w: usize, y: usize, x: usize) Widget.Box {
            if (async_query) {
                const h = @min(self.items + self.list_box.header_count, screen.h -| y);
                return .{ .y = y, .x = x, .w = w, .h = h };
            }
            self.view_rows = get_view_rows(screen) -| y;
            const h = @min(self.items + self.list_box.header_count, self.view_rows + self.list_box.header_count);
            return .{ .y = y, .x = x, .w = w, .h = h };
        }

        fn prepare_resize_top_center(self: *Self, screen: Widget.Box, w: usize) Widget.Box {
            const x = if (screen.w > w) (screen.w - w) / 2 else 0;
            return self.prepare_resize_at_x(screen, w, x);
        }

        fn prepare_resize_top_left(self: *Self, screen: Widget.Box, w: usize) Widget.Box {
            return self.prepare_resize_at_x(screen, w, 0);
        }

        fn prepare_resize_top_right(self: *Self, screen: Widget.Box, w: usize, padding: Widget.Style.Margin) Widget.Box {
            const x = if (screen.w > (w - padding.right)) (screen.w - w - padding.right) else 0;
            if (tui.mainview()) |mv| if (mv.is_view_centered()) {
                const centered_view_width = tui.config().centered_view_width;
                const right_edge = ((screen.w - centered_view_width) / 2) + centered_view_width;
                return self.prepare_resize_at_x(screen, w, @min(x, right_edge));
            };
            return align_right_px(self.prepare_resize_at_x(screen, w, x), padding, tui.window_frame().w);
        }

        fn align_right_px(client: Widget.Box, padding: Widget.Style.Margin, right_px: i32) Widget.Box {
            const root = tui.plane();
            const cw: i32 = root.cell_x();
            const ch: i32 = root.cell_y();
            const padded = client.from_client_box(padding);
            const frame_w: i32 = @as(i32, @intCast(padded.w)) * cw;
            var box = client;
            box.frame = .{
                .x = right_px - frame_w,
                .y = @as(i32, @intCast(padded.y)) * ch,
                .w = frame_w,
                .h = @as(i32, @intCast(padded.h)) * ch,
            };
            return box;
        }

        fn prepare_resize_bottom_right(self: *Self, screen: Widget.Box, w: usize, padding: Widget.Style.Margin) Widget.Box {
            const mv = tui.mainview() orelse return self.prepare_resize_top_right(screen, w, padding);
            const area = mv.editor_area_frame(); // absolute pixel extent of the editor area
            const root = tui.plane();
            const cw: i32 = root.cell_x();
            const ch: i32 = root.cell_y();

            const pad_l: i32 = @intCast(padding.left);
            const pad_r: i32 = @intCast(padding.right);
            const pad_t: i32 = @intCast(padding.top);
            const pad_b: i32 = @intCast(padding.bottom);
            const area_rows: usize = @intCast(@max(0, @divFloor(area.h, ch) - pad_t - pad_b));
            const avail_rows = @min(area_rows, get_view_rows(screen));
            self.view_rows = avail_rows -| self.list_box.header_count;
            const content_rows: usize = if (async_query)
                avail_rows
            else
                @min(self.items + self.list_box.header_count, avail_rows);

            const content_w_px: i32 = @as(i32, @intCast(w)) * cw;
            const content_h_px: i32 = @as(i32, @intCast(content_rows)) * ch;
            const frame_w: i32 = content_w_px + (pad_l + pad_r) * cw;
            const frame_h: i32 = content_h_px + (pad_t + pad_b) * ch;
            return .{
                .w = w,
                .h = content_rows,
                .frame = .{
                    .x = @max(area.x, area.x + area.w - frame_w),
                    .y = @max(area.y, area.y + area.h - frame_h),
                    .w = frame_w,
                    .h = frame_h,
                },
            };
        }

        fn prepare_resize_panel(self: *Self, screen: Widget.Box, w: usize, padding: Widget.Style.Margin) Widget.Box {
            const mv = tui.mainview() orelse return self.prepare_resize_top_right(screen, w, padding);
            const panel = mv.active_panel_plane() orelse return self.prepare_resize_top_right(screen, w, padding);
            const pf = panel.frame(); // absolute pixel extent of the panel
            const cw: i32 = panel.cell_x();
            const ch: i32 = panel.cell_y();

            // Start one row below the panel's title bar.
            const content_top_px: i32 = pf.y + ch;

            const content_top_row: usize = @intCast(@max(0, @divFloor(content_top_px, ch)));
            const avail_rows = screen.h -| content_top_row;
            self.view_rows = avail_rows -| self.list_box.header_count;
            const content_rows: usize = if (async_query)
                avail_rows
            else
                @min(self.items + self.list_box.header_count, avail_rows);

            const pad_l: i32 = @intCast(padding.left);
            const pad_r: i32 = @intCast(padding.right);
            const pad_t: i32 = @intCast(padding.top);
            const pad_b: i32 = @intCast(padding.bottom);
            const content_w_px: i32 = @as(i32, @intCast(w)) * cw;
            const content_h_px: i32 = @as(i32, @intCast(content_rows)) * ch;
            const content_x: i32 = pf.x + pf.w - content_w_px - pad_r * cw;
            return .{
                .w = w,
                .h = content_rows,
                .frame = .{
                    .x = @max(0, content_x - pad_l * cw),
                    .y = @max(0, content_top_px - pad_t * ch),
                    .w = content_w_px + (pad_l + pad_r) * cw,
                    .h = content_h_px + (pad_t + pad_b) * ch,
                },
            };
        }

        fn prepare_resize_primary_cursor(self: *Self, screen: Widget.Box, w: usize, padding: Widget.Style.Margin) Widget.Box {
            const mv = tui.mainview() orelse return self.prepare_resize_top_right(screen, w, padding);
            const ed = mv.get_active_editor() orelse return self.prepare_resize_top_right(screen, w, padding);
            const cursor = ed.get_primary_abs() orelse return self.prepare_resize_top_right(screen, w, padding);
            return self.prepare_resize_at_y_x(screen, w, cursor.row + 1 + padding.top, cursor.col);
        }

        fn prepare_resize_center(self: *Self, screen: Widget.Box, w: usize) Widget.Box {
            const x = if (screen.w > w) (screen.w - w) / 2 else 0;
            const h = @min(self.items + self.list_box.header_count, self.view_rows + self.list_box.header_count);
            const y = if (screen.h > h) (screen.h - h) / 2 else 0;
            self.view_rows = get_view_rows(screen) -| y;
            return .{ .y = y, .x = x, .w = w, .h = h };
        }

        fn after_resize_list_box(self: *Self, _: *ListBox.State(*Self), _: Widget.Box) void {
            return self.after_resize();
        }

        fn after_resize(self: *Self) void {
            if (async_query) return self.update_scrollbar();
            const rows = @min(self.total_items, self.view_rows);
            self.scroller.set_view(.{ .h = rows, .w = self.list_box.list.plane.dim_x() }, &self.list_box.list.plane);
            self.scroller.set_size(self.total_items, rows);
        }

        fn before_update_layer(ctx_: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx_ orelse return));
            self.scroller.update();
            if (self.scroller.take_owner_top()) |top| if (top != self.view_pos) {
                self.view_pos = top;
                self.fill_rows() catch {};
            };
            if (self.scroller.render()) tui.need_render(@src());
            self.list_box.set_scroll(self.scroller.pos(), self.scroller.draw_rows(), self.scroller.view_px());
        }

        fn after_submit_layer(ctx_: ?*anyopaque, handle: renderer.Layer.Handle) void {
            const self: *Self = @ptrCast(@alignCast(ctx_ orelse return));
            self.list_box.submit_items(handle);
        }

        fn on_list_mouse(self: *Self, m: tp.message) error{Exit}!bool {
            return self.scroller.receive_mouse(m);
        }

        fn do_resize(self: *Self, padding: Widget.Style.Margin) void {
            const box = self.prepare_resize(padding);
            self.list_box_layer.handle_resize(box.to_client_box(padding));
            self.after_resize();
        }

        fn get_view_rows(screen: Widget.Box) usize {
            var h = screen.h;
            if (h > 0) h = h / 5 * 4;
            return h;
        }

        fn on_scroll(self: *Self, _: tp.pid_ref, m: tp.message) error{Exit}!void {
            if (async_query) return;
            if (try m.match(.{ "scroll_to", tp.extract(&self.view_pos) })) {
                self.start_query(0) catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
        }

        fn update_scrollbar(self: *Self) void {
            if (self.list_box.scrollbar) |scrollbar|
                scrollbar.set(@intCast(@max(self.total_items, 1) - 1), @intCast(self.view_rows), @intCast(self.view_pos));
        }

        pub const ScrollDirection = enum { up, down };

        fn mouse_modal_scroll_up(self: *Self, _: *ModalBackground.State(*Self), mods: MouseEvent.Modifiers) void {
            if (@hasDecl(options, "scroll_background")) options.scroll_background(self, .up, mods);
        }

        fn mouse_modal_scroll_down(self: *Self, _: *ModalBackground.State(*Self), mods: MouseEvent.Modifiers) void {
            if (@hasDecl(options, "scroll_background")) options.scroll_background(self, .down, mods);
        }

        fn mouse_palette_menu_cancel(self: *Self, _: *ModalBackground.State(*Self), _: MouseEvent.Modifiers) void {
            self.cmd("palette_menu_cancel", .empty()) catch {};
        }

        pub fn receive(_: *Self, _: tp.pid_ref, _: tp.message) error{Exit}!bool {
            return false;
        }

        fn update_count_hint(self: *Self) void {
            if (@hasDecl(options, "update_count_hint")) return options.update_count_hint(self);
            self.inputbox.hint.clearRetainingCapacity();
            self.inputbox.hint.print(self.inputbox.allocator, "{d}/{d}", .{ self.total_items, self.entries.items.len }) catch {};
        }

        pub fn refresh_layout(self: *Self) void {
            const padding = tui.get_widget_style(widget_type).padding;
            self.do_resize(padding);
        }

        pub fn append_async_item(self: *Self, label: []const u8, on_click: ListBox.Options(*Self).ButtonClickHandler) !void {
            try self.list_box.add_item_with_handler(label, on_click);
            self.items += 1;
            self.total_items = self.items;
            self.refresh_layout();
            if (self.list_box.selected == null) self.list_box.select_down();
        }

        pub fn start_query(self: *Self, n: usize) !void {
            if (async_query) return options.query(self, self.inputbox.mini_editor.bytes());
            defer tui.reset_hover(@src());
            defer self.update_count_hint();
            const query = self.inputbox.mini_editor.bytes();
            self.longest = query.len;
            if (has_longest_width) {
                self.longest = @max(self.longest, options.longest_width(self));
            } else {
                for (self.entries.items) |entry|
                    self.longest = @max(self.longest, entry.label.len);
            }
            if (has_filter_entry and has_prepare_filter) options.prepare_filter(self, query);
            const reuse = has_filter_entry and query.len > 0 and
                has_reuse_matches and options.reuse_matches(self);
            if (reuse) {
                var kept: usize = 0;
                for (self.matches.items) |match| {
                    if (has_skip_entry and options.skip_entry(match.entry)) continue;
                    if (options.filter_entry(self, match.entry)) {
                        self.matches.items[kept] = match;
                        kept += 1;
                    }
                }
                self.matches.shrinkRetainingCapacity(kept);
            } else {
                self.clear_matches();
                if (query.len == 0) {
                    try self.matches.ensureTotalCapacity(self.allocator, self.entries.items.len);
                    for (self.entries.items) |*entry| self.matches.appendAssumeCapacity(make_match(entry, null));
                } else {
                    try self.query_entries(query);
                }
            }
            self.last_updated = null;
            self.total_items = self.matches.items.len;
            const rows = @min(self.total_items, self.view_rows);
            self.scroller.set_size(self.total_items, rows);
            if (self.initial_selected) |idx| {
                self.initial_selected = null;
                return self.select(idx);
            }
            self.scroller.jump_to(@min(self.view_pos, self.total_items -| rows));
            self.view_pos = self.scroller.top();
            _ = self.scroller.take_owner_top();
            self.select_index(if (self.total_items > 0) @min(self.view_pos + n, self.total_items - 1) else null, .jump);
            tui.refresh_hover(@src());
        }

        fn clear_matches(self: *Self) void {
            if (!has_filter_entry) {
                for (self.matches.items) |match| if (match.positions) |p| self.allocator.free(p);
            }
            self.matches.clearRetainingCapacity();
        }

        fn query_entries(self: *Self, query: []const u8) error{ OutOfMemory, WriteFailed }!void {
            if (has_filter_entry) {
                for (self.entries.items) |*entry| {
                    if (has_skip_entry and options.skip_entry(entry)) continue;
                    if (options.filter_entry(self, entry))
                        (try self.matches.addOne(self.allocator)).* = make_match(entry, null);
                }
                return;
            }
            var searcher = try fuzzig.Ascii.init(
                self.allocator,
                self.longest, // haystack max size
                self.longest, // needle max size
                .{ .case_sensitive = false },
            );
            defer searcher.deinit();

            const Scored = struct { match: Match, score: i32 };
            var scored: std.ArrayList(Scored) = .empty;
            defer scored.deinit(self.allocator);
            errdefer for (scored.items) |m| if (m.match.positions) |p| self.allocator.free(p);

            for (self.entries.items) |*entry| {
                if (has_skip_entry and options.skip_entry(entry)) continue;
                const match = searcher.scoreMatches(entry.label, query);
                const bonus: i32 = if (has_score_bonus) options.score_bonus(entry, query) else 0;
                if (match.score) |score| {
                    const positions = try self.allocator.dupe(usize, match.matches);
                    errdefer self.allocator.free(positions);
                    (try scored.addOne(self.allocator)).* = .{
                        .match = make_match(entry, positions),
                        .score = score + bonus,
                    };
                }
            }
            const less_fn = struct {
                fn less_fn(_: void, lhs: Scored, rhs: Scored) bool {
                    if (lhs.score != rhs.score) return lhs.score > rhs.score;
                    if (preserve_entry_order) return false;
                    if (has_compare_entries) return options.compare_entries(lhs.match.entry, rhs.match.entry);
                    return lhs.match.entry.label.len < rhs.match.entry.label.len;
                }
            }.less_fn;
            std.mem.sort(Scored, scored.items, {}, less_fn);
            try self.matches.ensureTotalCapacity(self.allocator, scored.items.len);
            for (scored.items) |m| self.matches.appendAssumeCapacity(m.match);
        }

        fn fill_rows(self: *Self) !void {
            defer tui.reset_hover(@src());
            self.items = 0;
            self.list_box.reset_items();
            const end = @min(self.total_items, self.view_pos + self.view_rows + 1);
            for (self.matches.items[@min(self.view_pos, end)..end]) |match|
                try options.add_list_box_entry(self, match.entry, match_positions(match));
            self.sync_selected();
            const padding = tui.get_widget_style(widget_type).padding;
            self.do_resize(padding);
            self.selection_updated();
        }

        fn sync_selected(self: *Self) void {
            const sel = self.selected orelse {
                self.list_box.selected = null;
                return;
            };
            self.list_box.selected = if (sel >= self.view_pos and sel < self.view_pos + self.items) sel - self.view_pos else null;
        }

        fn select_index(self: *Self, idx: ?usize, motion: enum { jump, glide }) void {
            self.selected = idx;
            if (idx) |sel| {
                const rows = @max(1, @min(self.total_items, self.view_rows));
                const top = self.scroller.dest();
                const new_top = if (sel < top) sel else if (sel >= top + rows) sel + 1 - rows else top;
                switch (motion) {
                    .jump => {
                        self.scroller.jump_to(new_top);
                        self.view_pos = self.scroller.top();
                        _ = self.scroller.take_owner_top();
                    },
                    .glide => self.scroller.glide_to(new_top),
                }
            }
            self.fill_rows() catch {};
        }

        pub fn refresh_rows(self: *Self) void {
            self.fill_rows() catch {};
        }

        pub fn select_match(self: *Self, idx: usize) void {
            self.select_index(idx, .jump);
        }

        pub fn selected_button(self: *Self) ?*ButtonType {
            if (self.list_box.get_selected()) |button| return button;
            if (async_query) return null;
            const sel = self.selected orelse return null;
            self.select_index(sel, .jump);
            return self.list_box.get_selected();
        }

        fn activate_selected(self: *Self) void {
            const button = self.selected_button() orelse return;
            button.opts.on_click(&button.opts.ctx, button, .{});
        }

        fn on_input_change(self: *Self) void {
            self.view_pos = 0;
            self.start_query(0) catch |e| self.logger.err("query", e);
        }

        fn delete_word(self: *Self) !void {
            if (no_query) return;
            try self.inputbox.mini_editor.buffer.delete_word_left();
            self.view_pos = 0;
            return self.start_query(0);
        }

        fn delete_code_point(self: *Self) !void {
            if (no_query) return;
            try self.inputbox.mini_editor.buffer.delete_backward();
            self.view_pos = 0;
            return self.start_query(0);
        }

        fn insert_code_point(self: *Self, c: u32) !void {
            if (no_query) return;
            try self.inputbox.mini_editor.buffer.insert_code_point(@intCast(c));
            self.view_pos = 0;
            return self.start_query(0);
        }

        fn insert_bytes(self: *Self, bytes: []const u8) !void {
            if (no_query) return;
            try self.inputbox.mini_editor.buffer.insert(bytes);
            self.view_pos = 0;
            return self.start_query(0);
        }

        fn paste_bytes(self: *Self, bytes: []const u8) !void {
            if (no_query) return;
            try self.inputbox.mini_editor.buffer.paste(bytes);
            self.view_pos = 0;
            return self.start_query(0);
        }

        fn cmd(_: *Self, name_: []const u8, ctx: command.Context) tp.result {
            try command.executeName(name_, ctx);
        }

        fn msg(_: *Self, text: []const u8) tp.result {
            return tp.self_pid().send(.{ "log", "home", text });
        }

        fn cmd_async(_: *Self, name_: []const u8) tp.result {
            return tp.self_pid().send(.{ "cmd", name_ });
        }

        fn selection_updated(self: *Self) void {
            if (!@hasDecl(options, "updated")) return;
            const button = self.list_box.get_selected();
            if (!async_query) {
                const current = if (button != null) self.selected else null;
                if (current != null and current == self.last_updated) return;
                self.last_updated = current;
            }
            options.updated(self, button) catch {};
        }

        fn select(self: *Self, idx: usize) void {
            if (self.total_items == 0) return self.select_index(null, .jump);
            const sel = @min(idx -| 1, self.total_items - 1);
            const rows = @min(self.total_items, self.view_rows);
            self.scroller.jump_to(@min(sel -| rows / 2, self.total_items - rows));
            self.select_index(sel, .jump);
        }

        const Direction = enum { up, down };

        fn selected_is_selectable(self: *Self) bool {
            if (!has_is_selectable) return true;
            const button = self.list_box.get_selected() orelse return true;
            return options.is_selectable(button);
        }

        fn selection_pos(self: *Self) usize {
            if (!async_query) return self.selected orelse 0;
            return self.view_pos + (self.list_box.selected orelse 0);
        }

        fn menu_move(self: *Self, direction: Direction) !bool {
            const pos = self.selection_pos();
            switch (direction) {
                .down => try self.menu_down(),
                .up => try self.menu_up(),
            }
            return self.selection_pos() != pos;
        }

        fn skip_unselectable(self: *Self, direction: Direction) !void {
            if (!has_is_selectable) return;
            while (!self.selected_is_selectable())
                if (!try self.menu_move(direction)) break;
            const reverse: Direction = switch (direction) {
                .down => .up,
                .up => .down,
            };
            while (!self.selected_is_selectable())
                if (!try self.menu_move(reverse)) break;
        }

        fn menu_down(self: *Self) !void {
            if (async_query) {
                self.list_box.select_down();
                return self.selection_updated();
            }
            if (self.total_items == 0) return;
            self.select_index(if (self.selected) |sel| @min(sel + 1, self.total_items - 1) else 0, .jump);
        }

        fn menu_up(self: *Self) !void {
            if (async_query) {
                self.list_box.select_up();
                return self.selection_updated();
            }
            if (self.total_items == 0) return;
            self.select_index((self.selected orelse 0) -| 1, .jump);
        }

        /// page moves glide, unless unselectable items must be skipped at the destination
        const page_motion = if (has_is_selectable) .jump else .glide;

        const cmds = struct {
            pub const Target = Self;
            const Ctx = command.Context;
            const Meta = command.Metadata;
            const Result = command.Result;

            pub fn palette_if_match(_: *Self, ctx: Ctx) Result {
                const type_name = @typeName(options);
                const self_base_name = if (std.mem.lastIndexOf(u8, type_name, ".")) |idx|
                    type_name[idx + 1 ..]
                else
                    type_name;
                var type_base_name: []const u8 = undefined;
                var if_command_name: []const u8 = undefined;
                var else_command_name: []const u8 = undefined;
                if (!try ctx.args.match(.{
                    tp.extract(&type_base_name),
                    tp.extract(&if_command_name),
                    tp.extract(&else_command_name),
                }))
                    return error.InvalidPaletteIfMatchArgument;
                const command_name = if (std.mem.eql(u8, type_base_name, self_base_name))
                    if_command_name
                else
                    else_command_name;
                try command.executeName(command_name, .empty_from(ctx));
            }
            pub const palette_if_match_meta: Meta = .{};

            pub fn palette_menu_down(self: *Self, _: Ctx) Result {
                try self.menu_down();
                try self.skip_unselectable(.down);
            }
            pub const palette_menu_down_meta: Meta = .{ .description = "Next item" };

            pub fn palette_menu_up(self: *Self, _: Ctx) Result {
                try self.menu_up();
                try self.skip_unselectable(.up);
            }
            pub const palette_menu_up_meta: Meta = .{ .description = "Previous item" };

            pub fn palette_menu_right(self: *Self, ctx: Ctx) Result {
                return palette_menu_down(self, ctx);
            }
            pub const palette_menu_right_meta: Meta = .{};

            pub fn palette_menu_left(self: *Self, ctx: Ctx) Result {
                return palette_menu_up(self, ctx);
            }
            pub const palette_menu_left_meta: Meta = .{};

            pub fn palette_menu_pagedown(self: *Self, _: Ctx) Result {
                if (async_query) {
                    self.list_box.select_last();
                    self.selection_updated();
                    return;
                }
                if (self.total_items == 0) return;
                self.select_index(@min((self.selected orelse 0) + self.view_rows, self.total_items - 1), page_motion);
                try self.skip_unselectable(.down);
            }
            pub const palette_menu_pagedown_meta: Meta = .{ .description = "Next page" };

            pub fn palette_menu_pageup(self: *Self, _: Ctx) Result {
                if (async_query) {
                    self.list_box.select_first();
                    self.selection_updated();
                    return;
                }
                if (self.total_items == 0) return;
                self.select_index((self.selected orelse 0) -| self.view_rows, page_motion);
                try self.skip_unselectable(.up);
            }
            pub const palette_menu_pageup_meta: Meta = .{ .description = "Previous page" };

            pub fn palette_menu_bottom(self: *Self, _: Ctx) Result {
                if (async_query) {
                    self.list_box.select_last();
                    self.selection_updated();
                    return;
                }
                if (self.total_items == 0) return;
                self.select_index(self.total_items - 1, .jump);
                try self.skip_unselectable(.up);
            }
            pub const palette_menu_bottom_meta: Meta = .{ .description = "Last item" };

            pub fn palette_menu_top(self: *Self, _: Ctx) Result {
                if (async_query) {
                    self.list_box.select_first();
                    self.selection_updated();
                    return;
                }
                if (self.total_items == 0) return;
                self.select_index(0, .jump);
                try self.skip_unselectable(.down);
            }
            pub const palette_menu_top_meta: Meta = .{ .description = "First item" };

            pub fn palette_menu_delete_item(self: *Self, ctx: Ctx) Result {
                if (@hasDecl(options, "delete_item")) {
                    const button = self.selected_button() orelse return;
                    const refresh = options.delete_item(self.list_box, button);
                    if (refresh) {
                        if (@hasDecl(options, "load_entries")) {
                            options.clear_entries(self);
                            self.longest_hint = try options.load_entries(self);
                            if (self.entries.items.len > 0)
                                self.initial_selected = if (async_query) self.list_box.selected else if (self.selected) |sel| sel + 1 else null;
                            try self.start_query(0);
                        } else {
                            return palette_menu_cancel(self, ctx);
                        }
                    }
                }
            }
            pub const palette_menu_delete_item_meta: Meta = .{
                .description = "Delete item",
                .icon = "󰗨",
            };

            pub fn palette_menu_action(self: *Self, ctx: Ctx) Result {
                if (@hasDecl(options, "action"))
                    try options.action(self, self.selected_button(), ctx);
            }
            pub const palette_menu_action_meta: Meta = .{ .arguments = &.{.string} };

            pub fn palette_menu_complete(self: *Self, _: Ctx) Result {
                if (@hasDecl(options, "complete"))
                    options.complete(self, self.selected_button()) catch {};
            }
            pub const palette_menu_complete_meta: Meta = .{ .description = "Complete selected item" };

            pub fn palette_menu_activate(self: *Self, _: Ctx) Result {
                if (has_activate_query and self.items == 0 and self.inputbox.mini_editor.bytes().len > 0) {
                    const activate = self.activate;
                    self.activate = .normal;
                    return options.activate_query(activate, self.inputbox.mini_editor.bytes());
                }
                self.activate_selected();
            }
            pub const palette_menu_activate_meta: Meta = .{ .description = "Select" };

            pub fn palette_menu_activate_alternate(self: *Self, ctx: Ctx) Result {
                self.activate = .alternate;
                return palette_menu_activate(self, ctx);
            }
            pub const palette_menu_activate_alternate_meta: Meta = .{ .description = "Select (alternate)" };

            pub fn palette_menu_preview_alternate(self: *Self, ctx: Ctx) Result {
                var mode: ActivateMode = .alternate;
                _ = try ctx.args.match(.{tp.extract(&mode)});
                if (self.preview == mode) return;
                self.preview = mode;
                if (@hasDecl(options, "updated")) options.updated(self, self.list_box.get_selected()) catch {};
                tui.need_render(@src());
            }
            pub const palette_menu_preview_alternate_meta: Meta = .{ .arguments = &.{.string} };

            pub fn palette_menu_insert(self: *Self, _: Ctx) Result {
                const activate = self.activate;
                self.activate = .normal;
                if (@hasDecl(options, "edit_selected"))
                    return options.edit_selected(self, self.selected_button());
                if (has_insert and self.inputbox.mini_editor.bytes().len > 0)
                    return options.insert(activate, self.inputbox.mini_editor.bytes());
            }
            pub const palette_menu_insert_meta: Meta = .{ .description = "Insert or edit item", .icon = "" };

            pub fn palette_menu_insert_alternate(self: *Self, ctx: Ctx) Result {
                self.activate = .alternate;
                return palette_menu_insert(self, ctx);
            }
            pub const palette_menu_insert_alternate_meta: Meta = .{ .description = "Insert or edit item (alternate)", .icon = "" };

            pub fn palette_menu_activate_quick(self: *Self, _: Ctx) Result {
                if (!self.quick_activate_enabled) return;
                if (self.selection_pos() > 0) self.activate_selected();
                self.quick_activate_enabled = false;
            }
            pub const palette_menu_activate_quick_meta: Meta = .{};

            pub fn palette_menu_cancel(self: *Self, ctx: Ctx) Result {
                if (@hasDecl(options, "cancel")) try options.cancel(self, ctx);
                try self.cmd("exit_overlay_mode", .empty_from(ctx));
            }
            pub const palette_menu_cancel_meta: Meta = .{ .description = "Cancel" };

            pub fn overlay_delete_word_left(self: *Self, _: Ctx) Result {
                self.delete_word() catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
            pub const overlay_delete_word_left_meta: Meta = .{ .description = "Delete word to the left" };

            pub fn overlay_delete_backwards(self: *Self, _: Ctx) Result {
                self.delete_code_point() catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
            pub const overlay_delete_backwards_meta: Meta = .{ .description = "Delete backwards" };

            pub fn overlay_insert_code_point(self: *Self, ctx: Ctx) Result {
                var egc: u32 = 0;
                if (!try ctx.args.match(.{tp.extract(&egc)}))
                    return error.InvalidPaletteInsertCodePointArgument;
                self.insert_code_point(egc) catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
            pub const overlay_insert_code_point_meta: Meta = .{ .arguments = &.{.integer} };

            pub fn overlay_insert_bytes(self: *Self, ctx: Ctx) Result {
                var bytes: []const u8 = undefined;
                if (!try ctx.args.match(.{tp.extract(&bytes)}))
                    return error.InvalidPaletteInsertBytesArgument;
                self.insert_bytes(bytes) catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
            pub const overlay_insert_bytes_meta: Meta = .{ .arguments = &.{.string} };

            pub fn overlay_next_widget_style(self: *Self, _: Ctx) Result {
                tui.set_next_style(widget_type);
                const padding = tui.get_widget_style(widget_type).padding;
                self.do_resize(padding);
                tui.need_render(@src());
                try tui.save_config();
            }
            pub const overlay_next_widget_style_meta: Meta = .{ .description = "Next palette style" };

            pub fn mini_mode_paste(self: *Self, ctx: Ctx) Result {
                var bytes: []const u8 = undefined;
                if (!try ctx.args.match(.{tp.extract(&bytes)}))
                    return error.InvalidPalettePasteArgument;
                self.paste_bytes(bytes) catch |e| return tp.exit_error(e, @errorReturnTrace());
            }
            pub const mini_mode_paste_meta: Meta = .{ .arguments = &.{.string} };
        };
    };
}
