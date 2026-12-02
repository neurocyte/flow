const std = @import("std");
const Allocator = std.mem.Allocator;

const Buffer = @import("Buffer");
const color = @import("color");
const syntax = @import("syntax");

const Plane = @import("renderer").Plane;
const style = @import("renderer").style;
const styles = @import("renderer").styles;
const command = @import("command");

const tui = @import("tui.zig");
const Widget = @import("Widget.zig");
const Panel = @import("Panel.zig");
const PanelInput = @import("PanelInput.zig");
const tp = @import("thespian");
const ed = @import("editor.zig");
const syntax_validator = @import("syntax_validator");

pub const name = @typeName(Self);

plane: Plane,
editor: *ed.Editor,
theme: ?*const Widget.Theme = null,
last_node: ?syntax.Node = null,
panel_input: PanelInput,

const Self = @This();

pub const panel_tag = "inspector";
pub const panel_singleton = true;

pub fn panel_title(_: *Self) []const u8 {
    return "Inspector";
}

pub fn panel_icon(_: *Self) []const u8 {
    return "";
}

pub fn create(allocator: Allocator, parent: Plane, _: command.Context) !Panel {
    const editor = tui.get_active_editor() orelse return error.NotFound;
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    self.* = .{
        .plane = try Plane.init(&(Widget.Box{}).opts_vscroll(name), parent),
        .editor = editor,
        .panel_input = try PanelInput.init(allocator, "inspector"),
    };
    return Panel.to(self);
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    self.panel_input.deinit(Widget.to(self));
    tui.message_filters().remove_ptr(self);
    self.plane.deinit();
    allocator.destroy(self);
}

pub fn focus(self: *Self) void {
    self.panel_input.focus(Widget.to(self));
}

pub fn unfocus(self: *Self) void {
    self.panel_input.unfocus(Widget.to(self));
}

pub fn receive(self: *Self, from: tp.pid_ref, m: tp.message) error{Exit}!bool {
    if (try PanelInput.receive_mouse(self, m)) return true;
    return self.panel_input.receive(from, m);
}

pub fn render(self: *Self, theme: *const Widget.Theme) bool {
    self.reset_style();
    self.theme = theme;
    self.plane.erase();
    self.plane.home();
    self.editor = tui.get_active_editor() orelse return false;
    const cursor = self.editor.get_primary().cursor;
    self.inspect_location(cursor.row, cursor.col);
    return false;
}

pub fn handle_resize(self: *Self, pos: Widget.Box) void {
    self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
    self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
}

fn inspect_location(self: *Self, row: usize, col: usize) void {
    const syn = self.editor.syntax orelse return;
    const root = (self.editor.buffer orelse return).root;
    const col_pos = root.get_line_width_to_pos(row, col, self.editor.metrics) catch return;
    const point: syntax.Point = .{ .row = @intCast(row), .column = @intCast(col_pos) };
    const depth = tui.config().syntax_injection_depth;
    if (!syn.highlights_at_point(self, dump_highlight, syntax_validator.Validator(*Self), point, depth))
        self.dump_ast_node(syn.node_at_point(point, depth) catch return);
}

fn get_buffer_text(self: *Self, buf: []u8, sel: Buffer.Selection) ?[]const u8 {
    const root = self.editor.get_current_root() orelse return null;
    return root.get_range(sel, buf, null, null, self.plane.metrics(self.editor.tab_width)) catch return null;
}

fn dump_highlight(self: *Self, scope: []const u8, _: u32, priority: i32, index: u32, ast_node: syntax.LocatedNode) error{Stop}!void {
    const sel = Buffer.Selection.from_range(ast_node.range(), self.editor.get_current_root() orelse return, self.editor.metrics);

    self.dump_ast_node(ast_node);

    var buf: [1024]u8 = undefined;
    const text = self.get_buffer_text(&buf, sel) orelse "";
    if (self.editor.style_lookup(self.theme, scope)) |token| {
        if (text.len > 14) {
            _ = self.plane.print("scope {d}({d}): {s} -> \"{s}...\" matched: {s}", .{
                priority,
                index,
                scope,
                text[0..15],
                Widget.scopes[token.id],
            }) catch {};
        } else {
            _ = self.plane.print("scope {d}({d}): {s} -> \"{s}\" matched: {s}", .{
                priority,
                index,
                scope,
                text,
                Widget.scopes[token.id],
            }) catch {};
        }
        self.show_color("fg", token.style.fg);
        self.show_color("bg", token.style.bg);
        self.show_font(token.style.fs);
        _ = self.plane.print("\n", .{}) catch {};
        return;
    }
    _ = self.plane.print("scope {d}({d}): {s} -> \"{s}\"\n", .{
        priority,
        index,
        scope,
        text,
    }) catch return;
}

fn dump_ast_node(self: *Self, ast_node: syntax.LocatedNode) void {
    const sel = Buffer.Selection.from_range(ast_node.range(), self.editor.get_current_root() orelse return, self.editor.metrics);
    var update_match: enum { no, add, set } = .no;
    var match = ed.Match.from_selection(sel);
    if (self.theme) |theme| match.style = .{ .bg = theme.editor_gutter_modified.fg };
    switch (self.editor.matches.items.len) {
        0 => {
            (self.editor.matches.addOne(self.editor.allocator) catch return).* = match;
            update_match = .add;
        },
        1 => {
            self.editor.matches.items[0] = match;
            update_match = .add;
        },
        2 => {
            self.editor.matches.items[0] = match;
            update_match = .set;
        },
        else => {},
    }

    const is_new_node = if (self.last_node) |last| !std.meta.eql(last, ast_node.node) else true;
    if (is_new_node) {
        const ast = ast_node.node.asSExpressionString();
        _ = self.plane.print("node: {s}\n", .{ast}) catch {};
        syntax.Node.freeSExpressionString(ast);
        if (ast_node.parent()) |parent| {
            const ast_parent = parent.node.asSExpressionString();
            _ = self.plane.print("parent: {s}\n", .{ast_parent}) catch {};
            syntax.Node.freeSExpressionString(ast_parent);
            const sel_parent = Buffer.Selection.from_range(parent.range(), self.editor.get_current_root() orelse return, self.editor.metrics);
            var match_parent = ed.Match.from_selection(sel_parent);
            if (self.theme) |theme| match_parent.style = .{ .bg = theme.editor_gutter_added.fg };
            switch (update_match) {
                .add => (self.editor.matches.addOne(self.editor.allocator) catch return).* = match_parent,
                .set => self.editor.matches.items[1] = match_parent,
                .no => {},
            }
        }
    }
    self.last_node = ast_node.node;
}

fn show_color(self: *Self, tag: []const u8, c_: ?Widget.Theme.Color) void {
    const theme = self.theme orelse return;
    if (c_) |c| {
        _ = self.plane.print(" {s}:", .{tag}) catch return;
        self.plane.set_bg_rgb(c) catch {};
        self.plane.set_fg_rgb(.{ .color = color.max_contrast(
            c.color,
            (theme.panel.fg orelse Widget.Theme.Color{ .color = 0xFFFFFF }).color,
            (theme.panel.bg orelse Widget.Theme.Color{ .color = 0x000000 }).color,
        ) }) catch {};
        _ = self.plane.print("#{x:0>6}", .{c.color}) catch return;
        self.reset_style();
        if (c.alpha != 0xff)
            _ = self.plane.print(" ɑ{x}", .{c.alpha}) catch return;
    }
}

fn show_font(self: *Self, font: ?Widget.Theme.FontStyle) void {
    if (font) |fs| switch (fs) {
        .normal => {
            self.plane.set_styles(styles.normal);
            _ = self.plane.print(" normal", .{}) catch return;
        },
        .bold => {
            self.plane.set_styles(styles.bold);
            _ = self.plane.print(" bold", .{}) catch return;
        },
        .italic => {
            self.plane.set_styles(styles.italic);
            _ = self.plane.print(" italic", .{}) catch return;
        },
        .underline => {
            self.plane.set_styles(styles.underline);
            _ = self.plane.print(" underline", .{}) catch return;
        },
        .undercurl => {
            self.plane.set_styles(styles.undercurl);
            _ = self.plane.print(" undercurl", .{}) catch return;
        },
        .strikethrough => {
            self.plane.set_styles(styles.struck);
            _ = self.plane.print(" strikethrough", .{}) catch return;
        },
        .bold_italic => {
            self.plane.set_styles(.{ .bold = true, .italic = true });
            _ = self.plane.print(" bold italic", .{}) catch return;
        },
        .italic_underline => {
            self.plane.set_styles(.{ .italic = true, .underline = true });
            _ = self.plane.print(" italic underline", .{}) catch return;
        },
        .bold_underline => {
            self.plane.set_styles(.{ .bold = true, .underline = true });
            _ = self.plane.print(" bold underline", .{}) catch return;
        },
        .bold_italic_underline => {
            self.plane.set_styles(.{ .bold = true, .italic = true, .underline = true });
            _ = self.plane.print(" bold italic underline", .{}) catch return;
        },
    };
    self.plane.set_styles(styles.normal);
}

fn reset_style(self: *Self) void {
    self.plane.set_base_style((self.theme orelse return).panel);
}
