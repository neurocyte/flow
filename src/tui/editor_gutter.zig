const std = @import("std");
const Allocator = std.mem.Allocator;
const tp = @import("thespian");
const tracy = @import("tracy");
const Diff = @import("diff").LineDiff;
const Kind = @import("diff").LineDiffKind;
const diff = @import("diff");
const cbor = @import("cbor");
const root = @import("soft_root").root;

const Plane = @import("renderer").Plane;
const Layer = @import("renderer").Layer;
const style = @import("renderer").style;
const styles = @import("renderer").styles;
const MouseEvent = @import("MouseEvent");
const command = @import("command");
const EventHandler = @import("EventHandler");

const Widget = @import("Widget.zig");
const MessageFilter = @import("MessageFilter.zig");
const tui = @import("tui.zig");
const SessionContext = @import("SessionContext");
const Menu = @import("Menu.zig");
const ed = @import("editor.zig");
const ScrollLayer = @import("ScrollLayer.zig");
const DigitStyle = @import("config").DigitStyle;
const LineNumberMode = @import("config").LineNumberMode;
const InlineVcsDiff = @import("config").InlineVcsDiff;

const State = struct { width: usize = 0 };

allocator: Allocator,
plane: Plane,
parent: Widget,

lines: u32 = 0,
view_top: u32 = 1,
line: usize = 0,
line_number_mode: ?LineNumberMode = null,
line_number_style: DigitStyle,
symbols: bool,
width: usize,
editor: *ed.Editor,
scroll_layer: ScrollLayer = undefined,
editor_widget: ?Widget = null,
indicator_hover: bool = false,
change_hover: ?Diff = null,
differ: diff.AsyncDiffer,
inline_vcs_diff: InlineVcsDiff,

const Self = @This();

pub fn create(allocator: Allocator, parent: Widget, event_source: Widget, editor: *ed.Editor, layer_id: *?Layer.Id) !Widget {
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .plane = try Plane.init(&(Widget.Box{}).opts(@typeName(Self)), parent.plane.*),
        .parent = parent,
        .line_number_mode = tui.config().gutter_line_numbers_mode,
        .line_number_style = tui.config().gutter_line_numbers_style,
        .symbols = tui.config().gutter_symbols,
        .width = undefined,
        .editor = editor,
        .differ = try diff.create(),
        .inline_vcs_diff = tui.config().inline_vcs_diff,
    };
    self.scroll_layer = try ScrollLayer.init(allocator, layer_id);
    self.update_width();
    try tui.message_filters().add(MessageFilter.bind(self, filter_receive));
    try event_source.subscribe(EventHandler.bind(self, handle_event));
    return self.widget();
}

pub fn widget(self: *Self) Widget {
    return Widget.to(self);
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    self.diff_symbols_clear();
    tui.message_filters().remove_ptr(self);
    self.scroll_layer.deinit();
    self.plane.deinit();
    allocator.destroy(self);
}

fn diff_symbols_clear(self: *Self) void {
    self.editor.changes.clearRetainingCapacity();
}

pub fn handle_event(self: *Self, _: tp.pid_ref, m: tp.message) tp.result {
    if (try m.match(.{ "E", "open", tp.string, true, tp.more }))
        return self.diff_update(false) catch |e| return tp.exit_error(e, @errorReturnTrace());
    if (try m.match(.{ "E", "update" }) or try m.match(.{ "E", "save", tp.more }))
        return self.diff_update(self.lines == 0) catch |e| return tp.exit_error(e, @errorReturnTrace());
    if (try m.match(.{ "E", "view", tp.extract(&self.lines), tp.any, tp.extract(&self.view_top) }))
        return self.update_width();
    if (try m.match(.{ "E", "pos", tp.extract(&self.lines), tp.extract(&self.line), tp.more }))
        return self.update_width();
    if (try m.match(.{ "E", "close" })) {
        self.lines = 0;
        self.line = 0;
    }
}

pub fn receive(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    var coord: MouseEvent.Coord = undefined;
    var mods: MouseEvent.Modifiers = .{};
    var line_number_mode: ?LineNumberMode = null;
    var line_number_style: DigitStyle = undefined;
    var inline_vcs_diff: InlineVcsDiff = undefined;

    var hover: bool = false;

    if (try m.match(.{ MouseEvent.Type.motion, tp.any, tp.extract(&coord), tp.any })) {
        self.set_hover(self.is_code_action_indicator(coord), self.change_at(coord));
        return false;
    }
    if (try m.match(.{ "H", tp.extract(&hover) })) {
        if (!hover) self.set_hover(false, null);
        return false;
    }
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.left, tp.extract(&coord), tp.any }))
        return self.primary_click(coord);
    if (try m.match(.{ MouseEvent.Type.release, MouseEvent.Button.left, tp.extract(&coord), tp.any }))
        return self.primary_release(coord);
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.middle, tp.more }))
        return self.middle_click();
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.right, tp.extract(&coord), tp.any }))
        return self.secondary_click(coord);
    if (try m.match(.{ MouseEvent.Type.drag, MouseEvent.Button.left, tp.extract(&coord), tp.any }))
        return self.primary_drag(coord);
    if (try m.match(.{ "scroll", tp.more }))
        return if (self.get_editor_widget()) |w| w.send(from, m) else false;
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.wheel_up, tp.any, tp.extract(&mods) }))
        return self.mouse_click_button4(mods);
    if (try m.match(.{ MouseEvent.Type.press, MouseEvent.Button.wheel_down, tp.any, tp.extract(&mods) }))
        return self.mouse_click_button5(mods);
    if (try m.match(.{ "line_number_mode", tp.extract(&line_number_mode) })) {
        self.line_number_mode = line_number_mode;
        return false;
    }
    if (try m.match(.{ "line_number_style", tp.extract(&line_number_style) })) {
        self.line_number_style = line_number_style;
        return false;
    }
    if (try m.match(.{ "inline_vcs_diff", tp.extract(&inline_vcs_diff) })) {
        self.set_inline_vcs_diff(inline_vcs_diff) catch |e| return tp.exit_error(e, @errorReturnTrace());
        return false;
    }

    return false;
}

fn update_width(self: *Self) void {
    if (self.line_number_mode == .none) return;
    const minimum = tui.config().gutter_width_minimum;
    const maximum = tui.config().gutter_width_maximum;
    const local = @max(int_width(self.lines), minimum);
    const width =
        switch (tui.config().gutter_width_mode) {
            .local => local,
            .global => blk: {
                const width = @max(SessionContext.get(State).width, local);
                SessionContext.get(State).width = @min(width, maximum);
                break :blk width;
            },
        };
    self.width = if (self.line_number_mode == .relative and width > minimum) minimum else @max(width, 2);
    self.width += if (self.symbols) 3 else 1;
}

pub fn layout(self: *Self) Widget.Layout {
    return .{ .static = self.get_width() };
}

inline fn get_width(self: *Self) usize {
    return if (self.line_number_mode != .none) self.width else if (self.symbols) 3 else 1;
}

fn get_numbering_mode(self: *const Self) LineNumberMode {
    return self.line_number_mode orelse switch (if (tui.input_mode()) |mode| mode.line_numbers else .absolute) {
        .relative => .relative,
        .inherit => if (tui.input_mode_outer()) |mode| from_mode_enum(mode.line_numbers) else .absolute,
        .absolute => .absolute,
    };
}

fn from_mode_enum(mode: anytype) LineNumberMode {
    return switch (mode) {
        .relative => .relative,
        .inherit => .absolute,
        .absolute => .absolute,
    };
}

fn view_rows(self: *const Self) u32 {
    return @intCast(self.plane.dim_y());
}

pub fn render(self: *Self, theme: *const Widget.Theme) bool {
    const frame = tracy.initZone(@src(), .{ .name = "gutter render" });
    defer frame.deinit();
    const widget_plane = self.plane;
    defer self.plane = widget_plane;
    self.scroll_layer.prepare(&widget_plane, widget_plane.dim_y() + @intFromBool(self.editor.scroll_offset() > 0), widget_plane.dim_x());
    self.plane = self.scroll_layer.plane;
    self.plane.set_base_style(theme.editor);
    self.plane.erase();
    self.plane.home();
    self.plane.set_style(theme.editor_gutter);
    _ = self.plane.fill(" ");
    switch (self.get_numbering_mode()) {
        .only_current => self.render_current(theme),
        .multiples_of_five => self.render_multiples_of_n(theme, 5),
        .multiples_of_ten => self.render_multiples_of_n(theme, 10),
        .relative => self.render_relative(theme),
        .absolute => self.render_linear(theme),
        .none => self.render_none(theme),
    }
    self.render_diff_line_backgrounds(theme);
    if (self.symbols) {
        self.render_diagnostics(theme);
        self.render_code_action_indicator(theme);
    }
    return false;
}

pub fn render_none(self: *Self, theme: *const Widget.Theme) void {
    var pos: usize = 0;
    var linenum = self.view_top + 1;
    var rows = self.view_rows();
    var diff_symbols = self.editor.changes.items;
    while (rows > 0) : (rows -= 1) {
        if (linenum > self.lines) return;
        self.render_focused_line(pos, linenum - 1);
        if (highlight() and linenum == self.line + 1)
            self.render_line_highlight(pos, theme);
        self.render_diff_symbols(&diff_symbols, pos, linenum, theme);
        pos += 1;
        linenum += 1;
    }
}

pub fn render_linear(self: *Self, theme: *const Widget.Theme) void {
    var pos: usize = 0;
    var linenum = self.view_top + 1;
    var rows = self.view_rows();
    var diff_symbols = self.editor.changes.items;
    while (rows > 0) : (rows -= 1) {
        if (linenum > self.lines) return;
        if (linenum == self.line + 1) {
            self.plane.set_style(.{ .fg = theme.editor_gutter_active.fg });
            self.plane.on_styles(styles.bold);
        } else {
            self.plane.set_style(.{ .fg = theme.editor_gutter.fg });
            self.plane.off_styles(styles.bold);
        }
        self.plane.cursor_move_yx(@intCast(pos), 0);
        try self.print_digits(linenum, self.line_number_style);
        self.render_focused_line(pos, linenum - 1);
        if (highlight() and linenum == self.line + 1)
            self.render_line_highlight(pos, theme);
        self.render_diff_symbols(&diff_symbols, pos, linenum, theme);
        pos += 1;
        linenum += 1;
    }
}

pub fn render_relative(self: *Self, theme: *const Widget.Theme) void {
    const row: isize = @intCast(self.view_top + 1);
    const line: isize = @intCast(self.line + 1);
    var pos: usize = 0;
    var linenum: isize = row - line;
    var abs_linenum = self.view_top + 1;
    var rows = self.view_rows();
    var diff_symbols = self.editor.changes.items;
    while (rows > 0) : (rows -= 1) {
        if (self.lines > @as(u32, @intCast(row)) and pos > self.lines - @as(u32, @intCast(row))) return;
        self.plane.set_style(if (linenum == 0) theme.editor_gutter_active else theme.editor_gutter);
        const val = @abs(if (linenum == 0) line else linenum);

        self.plane.cursor_move_yx(@intCast(pos), 0);
        if (val > 999999)
            _ = self.plane.print_aligned_right(@intCast(pos), "==> ", .{}) catch {}
        else
            self.print_digits(val, self.line_number_style) catch {};

        self.render_focused_line(pos, abs_linenum - 1);
        if (highlight() and linenum == 0)
            self.render_line_highlight(pos, theme);
        self.render_diff_symbols(&diff_symbols, pos, abs_linenum, theme);
        pos += 1;
        linenum += 1;
        abs_linenum += 1;
    }
}

pub fn render_current(self: *Self, theme: *const Widget.Theme) void {
    var pos: usize = 0;
    var linenum = self.view_top + 1;
    var rows = self.view_rows();
    var diff_symbols = self.editor.changes.items;
    while (rows > 0) : (rows -= 1) {
        if (linenum > self.lines) return;
        if (linenum == self.line + 1) {
            self.plane.cursor_move_yx(@intCast(pos), 0);
            self.plane.set_style(.{ .fg = theme.editor_gutter_active.fg });
            self.plane.on_styles(styles.bold);
            try self.print_digits(linenum, self.line_number_style);
        }
        self.render_focused_line(pos, linenum - 1);
        if (highlight() and linenum == self.line + 1) self.render_line_highlight(pos, theme);
        self.render_diff_symbols(&diff_symbols, pos, linenum, theme);
        pos += 1;
        linenum += 1;
    }
}

pub fn render_multiples_of_n(self: *Self, theme: *const Widget.Theme, n: u32) void {
    var pos: usize = 0;
    var linenum = self.view_top + 1;
    var rows = self.view_rows();
    var diff_symbols = self.editor.changes.items;
    while (rows > 0) : (rows -= 1) {
        if (linenum > self.lines) return;
        const multiple_of_n = linenum % n == 0;
        const current_line = linenum == self.line + 1;
        if (current_line or multiple_of_n) {
            self.plane.cursor_move_yx(@intCast(pos), 0);
            if (current_line) {
                self.plane.set_style(.{ .fg = theme.editor_gutter_active.fg });
                self.plane.on_styles(styles.bold);
            } else {
                self.plane.set_style(.{ .fg = theme.editor_gutter.fg });
                self.plane.off_styles(styles.bold);
            }
            try self.print_digits(linenum, self.line_number_style);
        }
        self.render_focused_line(pos, linenum - 1);
        if (current_line and highlight()) self.render_line_highlight(pos, theme);
        self.render_diff_symbols(&diff_symbols, pos, linenum, theme);
        pos += 1;
        linenum += 1;
    }
}

fn render_diff_line_backgrounds(self: *Self, theme: *const Widget.Theme) void {
    if (theme.diff_editor_gutter_inserted_line.bg == null and theme.diff_editor_gutter_removed_line.bg == null) return;
    const lines = self.allocator.alloc(?ed.DiffLine, self.view_rows()) catch return;
    defer self.allocator.free(lines);
    self.editor.get_diff_lines(self.view_top, lines);
    self.editor.get_vcs_changed_lines(self.view_top, lines);
    for (lines, 0..) |line, pos| {
        const line_style = switch (line orelse continue) {
            .inserted => theme.diff_editor_gutter_inserted_line,
            .removed => theme.diff_editor_gutter_removed_line,
        };
        for (0..self.get_width()) |i| {
            self.plane.cursor_move_yx(@intCast(pos), @intCast(i));
            var cell = self.plane.cell_init();
            _ = self.plane.at_cursor_cell(&cell) catch return;
            cell.set_style_bg(line_style);
            _ = self.plane.putc(&cell) catch {};
        }
    }
}

fn render_focused_line(self: *Self, pos: usize, row: usize) void {
    if (!self.editor.is_focused_line(row)) return;
    const alpha = tui.config().highlight_columns_alpha;
    for (0..self.get_width()) |i| {
        self.plane.cursor_move_yx(@intCast(pos), @intCast(i));
        var cell = self.plane.cell_init();
        _ = self.plane.at_cursor_cell(&cell) catch return;
        cell.dim_bg(alpha);
        _ = self.plane.putc(&cell) catch {};
    }
}

inline fn render_line_highlight(self: *Self, pos: usize, theme: *const Widget.Theme) void {
    for (0..self.get_width()) |i| {
        self.plane.cursor_move_yx(@intCast(pos), @intCast(i));
        var cell = self.plane.cell_init();
        _ = self.plane.at_cursor_cell(&cell) catch return;
        cell.set_style_bg(theme.editor_line_highlight);
        _ = self.plane.putc(&cell) catch {};
    }
}

inline fn diff_symbol_end(sym: Diff) usize {
    return sym.line + if (sym.kind == .delete) 1 else @max(sym.lines, 1);
}

inline fn render_diff_symbols(self: *Self, diff_symbols: *[]Diff, pos: usize, linenum_: usize, theme: *const Widget.Theme) void {
    if (!tui.config().gutter_diffs) return;
    const linenum = linenum_ - 1;
    if (diff_symbols.len == 0) return;
    while (diff_symbol_end((diff_symbols.*)[0]) <= linenum) {
        diff_symbols.* = (diff_symbols.*)[1..];
        if (diff_symbols.len == 0) return;
    }

    if ((diff_symbols.*)[0].line > linenum) return;

    while ((diff_symbols.*)[0].line <= linenum) {
        self.render_diff((diff_symbols.*)[0], pos, linenum, theme);
        diff_symbols.* = (diff_symbols.*)[1..];
        if (diff_symbols.len == 0) return;
    }
}

inline fn render_diff(self: *Self, sym: Diff, pos: usize, linenum: usize, theme: *const Widget.Theme) void {
    const hover = is_same_change(self.change_hover, sym);
    const char = switch (sym.kind) {
        .insert => if (hover) "▐" else "┃",
        .modify => if (hover) "▐" else "┃",
        .delete => if (hover) "▀" else "▔",
    };

    const end = diff_symbol_end(sym);
    if (end <= linenum) return;
    var rows = @min(end - linenum, self.view_rows() -| pos);
    while (rows > 0) : (rows -= 1) {
        self.plane.cursor_move_yx(@intCast(pos + rows - 1), @intCast(self.get_width() - 1));
        var cell = self.plane.cell_init();
        _ = self.plane.at_cursor_cell(&cell) catch return;
        cell.set_style_fg(switch (sym.kind) {
            .insert => theme.editor_gutter_added,
            .modify => theme.editor_gutter_modified,
            .delete => theme.editor_gutter_deleted,
        });
        _ = self.plane.cell_load(&cell, char) catch {};
        _ = self.plane.putc(&cell) catch {};
    }
}

fn render_diagnostics(self: *Self, theme: *const Widget.Theme) void {
    if (tui.config().inline_diagnostics.show_indicator())
        for (self.editor.diagnostics.items) |*diag| self.render_diagnostic(diag, theme);
}

const code_action_icon = "󰌵";

fn code_action_indicator_y(self: *const Self) ?usize {
    const row = self.editor.code_action_indicator_row() orelse return null;
    return if (self.view_top <= row and row < self.view_top + self.view_rows()) row - self.view_top else null;
}

fn render_code_action_indicator(self: *Self, theme: *const Widget.Theme) void {
    const y = self.code_action_indicator_y() orelse return;
    self.plane.cursor_move_yx(@intCast(y), 0);
    var cell = self.plane.cell_init();
    _ = self.plane.at_cursor_cell(&cell) catch return;
    cell.set_style_fg(theme.editor_warning);
    _ = self.plane.cell_load(&cell, code_action_icon) catch {};
    _ = self.plane.putc(&cell) catch {};
}

fn render_diagnostic(self: *Self, diag: *const ed.Diagnostic, theme: *const Widget.Theme) void {
    const row = diag.sel.begin.row;
    if (!(self.view_top <= row and row < self.view_top + self.view_rows())) return;
    const style_ = switch (diag.get_severity()) {
        .Error => theme.editor_error,
        .Warning => theme.editor_warning,
        .Information => theme.editor_information,
        .Hint => theme.editor_hint,
    };
    const icon = switch (diag.get_severity()) {
        .Error => "",
        .Warning => "",
        .Information => "",
        .Hint => "",
    };
    const y = row - self.view_top;
    self.plane.cursor_move_yx(@intCast(y), 0);
    var cell = self.plane.cell_init();
    _ = self.plane.at_cursor_cell(&cell) catch return;
    cell.set_style_fg(style_);
    _ = self.plane.cell_load(&cell, icon) catch {};
    _ = self.plane.putc(&cell) catch {};
}

fn get_editor_widget(self: *Self) ?Widget {
    if (self.editor_widget == null) self.editor_widget = self.parent.get("editor");
    return self.editor_widget;
}

fn focus_editor(self: *Self) void {
    _ = tui.set_focus_by_widget(self.get_editor_widget() orelse return);
}

fn editor_row(self: *Self, coord: MouseEvent.Coord) i32 {
    return coord.to_cell(self.scroll_layer.geometry(&self.plane)).row;
}

fn primary_click(self: *Self, coord: MouseEvent.Coord) error{Exit}!bool {
    self.focus_editor();
    if (self.is_code_action_indicator(coord)) return true;
    if (self.change_at(coord)) |_| return true;
    var line = self.view_top + 1;
    line += @intCast(self.editor_row(coord));
    if (line > self.lines) line = self.lines;
    try command.executeName("goto_line", .fmt(.{line}));
    try command.executeName("goto_column", .fmt(.{1}));
    try command.executeName("select_end", .empty());
    try command.executeName("select_right", .empty());
    return true;
}

fn primary_drag(self: *Self, coord: MouseEvent.Coord) error{Exit}!bool {
    self.focus_editor();
    try command.executeName("drag_to", command.fmt(.{ self.editor_row(coord) + 1, 0 }));
    return true;
}

const menu: Menu = .{ .items = &.{
    .{ .command = .{ .command = "gutter_mode_next", .on_activate = .keep_open } },
    .{ .command = .{ .command = "gutter_style_next", .on_activate = .keep_open } },
    .{ .command = .{ .command = "toggle_gutter_diffs", .on_activate = .keep_open } },
    .separator,
    .{ .command = .{ .command = "goto_next_change" } },
    .{ .command = .{ .command = "goto_prev_change" } },
    .{ .command = .{ .command = "goto_next_diagnostic" } },
    .{ .command = .{ .command = "goto_prev_diagnostic" } },
    .separator,
    .{ .command = .{ .command = "goto" } },
} };

fn is_code_action_indicator(self: *const Self, coord: MouseEvent.Coord) bool {
    const cell = coord.to_cell(self.scroll_layer.geometry(&self.plane));
    const y = self.code_action_indicator_y() orelse return false;
    return cell.col == 0 and cell.row == y;
}

/// the change whose diff symbol is under the mouse
fn change_at(self: *const Self, coord: MouseEvent.Coord) ?Diff {
    if (!tui.config().gutter_diffs) return null;
    const cell = coord.to_cell(self.scroll_layer.geometry(&self.plane));
    if (cell.row < 0 or cell.col < 0 or cell.col != @as(i32, self.plane.dim_x()) - 1) return null;
    return self.editor.get_change_at(self.view_top + @as(usize, @intCast(cell.row)));
}

pub fn submit_content(self: *Self, parent: ?Layer.Handle) void {
    self.scroll_layer.submit(&self.plane, .{ .row = 0, .col = 0, .yoffset = self.editor.scroll_offset() }, .{ 0, self.editor.view_px[1] }, .{ .parent = parent });
}

fn is_same_change(a_: ?Diff, b: Diff) bool {
    const a = a_ orelse return false;
    return a.kind == b.kind and a.line == b.line and a.lines == b.lines;
}

fn set_hover(self: *Self, indicator: bool, change: ?Diff) void {
    const same_change = if (change) |c| is_same_change(self.change_hover, c) else self.change_hover == null;
    if (self.indicator_hover == indicator and same_change) return;
    self.indicator_hover = indicator;
    self.change_hover = change;
    tui.rdr().request_mouse_cursor_pointer(indicator or change != null);
    tui.need_render(@src());
}

// the menu and the vcs status overlay open on release, a release on an open menu would close it again
fn primary_release(self: *Self, coord: MouseEvent.Coord) error{Exit}!bool {
    if (self.is_code_action_indicator(coord)) {
        try command.executeName("code_action", .empty());
        return true;
    }
    const change = self.change_at(coord) orelse return false;
    const file_path = self.editor.file_path orelse return false;
    self.set_hover(false, null);
    try command.executeName("show_vcs_status", command.fmt(.{ file_path, change.line + 1 }));
    return true;
}

fn secondary_click(self: *Self, coord: MouseEvent.Coord) error{Exit}!bool {
    self.focus_editor();
    const cell = coord.to_cell(.{ .cell_width = self.plane.cell_x(), .cell_height = self.plane.cell_y() });
    tui.open_menu(&menu, .below(.{ .y = cell.row, .x = cell.col }), null) catch |e|
        std.log.err("gutter menu: {t}", .{e});
    return true;
}

fn middle_click(_: *Self) error{Exit}!bool {
    try command.executeName("gutter_style_next", .empty());
    return true;
}

fn mouse_click_button4(self: *Self, mods: MouseEvent.Modifiers) error{Exit}!bool {
    self.editor.mouse_scroll_up(root.get_now(), tui.mouse_actions(mods));
    return true;
}

fn mouse_click_button5(self: *Self, mods: MouseEvent.Modifiers) error{Exit}!bool {
    self.editor.mouse_scroll_down(root.get_now(), tui.mouse_actions(mods));
    return true;
}

fn set_inline_vcs_diff(self: *Self, value: InlineVcsDiff) !void {
    if (value == self.inline_vcs_diff) return;
    const previous = self.inline_vcs_diff;
    self.inline_vcs_diff = value;
    tui.need_render(@src());
    if (value == .none) return self.editor.clear_word_changes();
    if (previous == .none) return self.diff_update(self.lines == 0);
}

fn diff_update(self: *Self, clear: bool) !void {
    if (clear or self.lines > root.max_diff_lines) {
        self.diff_symbols_clear();
        self.editor.clear_word_changes();
        return;
    }
    const buffer = self.editor.buffer orelse return;
    const ctx = try self.allocator.create(DiffContext);
    errdefer self.allocator.destroy(ctx);
    ctx.* = .{
        .allocator = self.allocator,
        .file_path = try self.allocator.dupe(u8, self.editor.file_path orelse ""),
        .version = buffer.version(),
    };
    errdefer self.allocator.free(ctx.file_path);
    const inline_vcs_diff = if (self.editor.inline_vcs_diff() == .none) .none else self.inline_vcs_diff;
    const detail: diff.Detail = switch (inline_vcs_diff) {
        .none => .lines,
        .words => .words,
    };
    if (!try self.differ.diff_buffer(diff_result, @intFromPtr(ctx), buffer, detail)) ctx.deinit();
}

const DiffContext = struct {
    allocator: std.mem.Allocator,
    file_path: []u8,
    version: usize,

    fn deinit(self: *@This()) void {
        self.allocator.free(self.file_path);
        self.allocator.destroy(self);
    }
};

fn diff_result(from: tp.pid_ref, data: usize, edits: []Diff, words: []const diff.LineWords) void {
    const ctx: *DiffContext = @ptrFromInt(data);
    defer ctx.deinit();
    diff_result_send(from, ctx, edits, words) catch |e| @import("log").err(@typeName(Self), "diff", e);
}

fn diff_result_send(from: tp.pid_ref, ctx: *DiffContext, edits: []Diff, words: []const diff.LineWords) !void {
    var buf: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer buf.deinit();
    const writer = &buf.writer;
    try cbor.writeArrayHeader(writer, 4);
    try cbor.writeValue(writer, "DIFF");
    try cbor.writeValue(writer, ctx.file_path);
    try cbor.writeArrayHeader(writer, edits.len);
    var next_words = words;
    for (edits) |edit| {
        const edit_words = if (edit.kind == .modify and next_words.len >= edit.lines and next_words[0].line == edit.line)
            next_words[0..edit.lines]
        else
            null;
        try cbor.writeArrayHeader(writer, if (edit_words == null) 3 else 4);
        try cbor.writeValue(writer, switch (edit.kind) {
            .insert => "I",
            .modify => "M",
            .delete => "D",
        });
        try cbor.writeValue(writer, edit.line);
        try cbor.writeValue(writer, edit.lines);
        if (edit_words) |line_words| {
            try write_line_words(writer, line_words);
            next_words = next_words[edit.lines..];
        }
    }
    try cbor.writeValue(writer, ctx.version);
    from.send_raw(tp.message{ .buf = buf.written() }) catch return;
}

fn write_line_words(writer: *std.Io.Writer, words: []const diff.LineWords) !void {
    try cbor.writeArrayHeader(writer, words.len);
    for (words) |line| {
        try cbor.writeArrayHeader(writer, 2);
        try cbor.writeArrayHeader(writer, line.changes.len);
        for (line.changes) |range| try cbor.writeValue(writer, .{ range.begin, range.end });
        try cbor.writeArrayHeader(writer, line.deletions.len);
        for (line.deletions) |deletion| try cbor.writeValue(writer, .{ deletion.point, deletion.text });
    }
}

pub fn process_diff(self: *Self, cb: []const u8, version: usize) MessageFilter.Error!void {
    var iter = cb;
    self.diff_symbols_clear();
    const buffer = self.editor.buffer orelse return;
    const current = buffer.version() == version and self.inline_vcs_diff != .none and self.editor.inline_vcs_diff() != .none;
    if (current) self.editor.clear_word_changes();
    var count = try cbor.decodeArrayHeader(&iter);
    while (count > 0) : (count -= 1) {
        var line: usize = undefined;
        var lines: usize = undefined;
        var words: []const u8 = undefined;
        if (try cbor.matchValue(&iter, .{ "I", cbor.extract(&line), cbor.extract(&lines) })) {
            try self.process_edit(.insert, line, lines);
            continue;
        }
        if (try cbor.matchValue(&iter, .{ "M", cbor.extract(&line), cbor.extract(&lines) })) {
            try self.process_edit(.modify, line, lines);
            continue;
        }
        if (try cbor.matchValue(&iter, .{ "M", cbor.extract(&line), cbor.extract(&lines), cbor.extract_cbor(&words) })) {
            try self.process_edit(.modify, line, lines);
            if (current) try self.process_line_words(line, words);
            continue;
        }
        if (try cbor.matchValue(&iter, .{ "D", cbor.extract(&line), cbor.extract(&lines) })) {
            try self.process_edit(.delete, line, lines);
            continue;
        }
    }
}

fn process_line_words(self: *Self, first_line: usize, words: []const u8) !void {
    var iter = words;
    const lines = try cbor.decodeArrayHeader(&iter);
    for (first_line..first_line + lines) |line| {
        var changes: []const u8 = undefined;
        var deletions: []const u8 = undefined;
        if (!try cbor.matchValue(&iter, .{ cbor.extract_cbor(&changes), cbor.extract_cbor(&deletions) })) return;
        var count = try cbor.decodeArrayHeader(&changes);
        while (count > 0) : (count -= 1) {
            var begin: usize = undefined;
            var end: usize = undefined;
            if (!try cbor.matchValue(&changes, .{ cbor.extract(&begin), cbor.extract(&end) })) return;
            try self.editor.add_word_change(line, begin, end);
        }
        count = try cbor.decodeArrayHeader(&deletions);
        while (count > 0) : (count -= 1) {
            var point: usize = undefined;
            var text: []const u8 = undefined;
            if (!try cbor.matchValue(&deletions, .{ cbor.extract(&point), cbor.extract(&text) })) return;
            try self.editor.add_word_deletion(line, point, text);
        }
    }
}

fn process_edit(self: *Self, kind: Kind, line: usize, lines: usize) !void {
    (try self.editor.changes.addOne(self.allocator)).* = .{ .kind = kind, .line = line, .lines = lines };
}

pub fn filter_receive(self: *Self, _: tp.pid_ref, m: tp.message) MessageFilter.Error!bool {
    var file_path: []const u8 = undefined;
    var cb: []const u8 = undefined;
    var version: usize = undefined;
    if (cbor.match(m.buf, .{ "DIFF", tp.extract(&file_path), tp.extract_cbor(&cb), tp.extract(&version) }) catch false) {
        if (std.mem.eql(u8, file_path, self.editor.file_path orelse return false)) {
            try self.process_diff(cb, version);
            tui.need_render(@src());
            return true;
        }
    }
    return false;
}

fn int_width(n_: usize) usize {
    var n = n_;
    var size: usize = 1;
    while (true) {
        n /= 10;
        if (n == 0) return size;
        size += 1;
    }
}

fn print_digits(self: *Self, n_: anytype, style_: DigitStyle) !void {
    var n = n_;
    var buf: [12][]const u8 = undefined;
    var digits: std.ArrayList([]const u8) = .initBuffer(&buf);
    while (true) {
        digits.addOneAssumeCapacity().* = get_digit(n % 10, style_);
        n /= 10;
        if (n == 0) break;
    }
    std.mem.reverse([]const u8, digits.items);
    self.plane.cursor_move_yx(@intCast(self.plane.cursor_y()), @intCast(self.width -| digits.items.len -| 1));
    for (digits.items) |digit| _ = try self.plane.putstr(digit);
}

pub fn print_digit(plane: *Plane, n: anytype, style_: DigitStyle) !void {
    _ = try plane.putstr(get_digit(n, style_));
}

const get_digit = @import("fonts.zig").get_digit;

fn highlight() bool {
    return tui.config().highlight_current_line_gutter;
}
