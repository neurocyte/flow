const std = @import("std");
const builtin = @import("builtin");
const tp = @import("thespian");
const shell = @import("shell");
const cbor = @import("cbor");
const bin_path = @import("bin_path");
const log = @import("log");
const Buffer = @import("Buffer");
const EditSet = @import("EditSet");
const ripgrep = @import("ripgrep");
const tracy = @import("tracy");
const text_manip = @import("text_manip");
const syntax = @import("syntax");
const file_type_config = @import("file_type_config");
const project_manager = @import("project_manager");
const root_mod = @import("soft_root").root;
const file_link = @import("file_link");
const syntax_validator = @import("syntax_validator");
const richdoc = @import("richdoc");
const jump_labels = @import("jump_labels.zig");

const Plane = @import("renderer").Plane;
const Cell = @import("renderer").Cell;
const Layer = @import("renderer").Layer;
const input = @import("input");
const MouseEvent = @import("MouseEvent");
const command = @import("command");
const EventHandler = @import("EventHandler");
const snippet = @import("snippet");
const snippet_variables = @import("snippet_variables.zig");
const Diff = @import("diff").LineDiff;

const scrollbar_v = @import("scrollbar_v.zig");
const scrollbar_marks = @import("scrollbar_marks.zig");
const editor_gutter = @import("editor_gutter.zig");
const ScrollLayer = @import("ScrollLayer.zig");
const Widget = @import("Widget.zig");
const MessageFilter = @import("MessageFilter.zig");
const Menu = @import("Menu.zig");
const buffer_lsp = @import("buffer_lsp.zig");
const syntax_worker = @import("syntax_worker.zig");
const WidgetList = @import("WidgetList.zig");
const tui = @import("tui.zig");
const IndentMode = @import("config").IndentMode;
const FinalNewlineMode = @import("config").FinalNewlineMode;
const WhitespaceMode = @import("config").WhitespaceMode;
const CodeActionIndicatorMode = @import("config").CodeActionIndicatorMode;
const info_view = @import("info_view.zig");
const link_dispatch = @import("link_dispatch.zig");
const ScrollAnimation = @import("ScrollAnimation.zig");

pub const Cursor = Buffer.Cursor;
const lsp_types = @import("lsp_types");
const CompletionProviders = @import("CompletionProviders.zig");
pub const View = Buffer.View;
pub const Selection = Buffer.Selection;

const Allocator = std.mem.Allocator;

const double_click_time_ms = 350;
const syntax_full_reparse_time_limit = 0; // ms (0 = always use incremental)

pub const bracket_search_radius = if (builtin.mode == std.builtin.OptimizeMode.debug) 8_192 else 65_536;

pub const max_matches = if (builtin.mode == std.builtin.OptimizeMode.debug) 10_000 else 100_000;
pub const max_match_lines = 15;
pub const max_match_batch = if (builtin.mode == std.builtin.OptimizeMode.debug) 100 else 1000;
pub const min_diagnostic_view_len = 5;

pub const whitespace = struct {
    pub const char = struct {
        pub const visible = "·";
        pub const blank = " ";
        pub const indent = "│";
        pub const eol = "󰌑"; // alternatives: "$", "⏎", "󰌑", "↩", "↲", "⤶", "󱞱", "󱞲", "⤦", "¬", "␤", "❯", "❮"
        pub const tab_begin = "-";
        pub const tab_end = ">";
    };
};

pub const PosType = enum { column, byte };

pub const DiffLine = enum { inserted, removed };

fn diff_line_kind(range: syntax.Range, scope: []const u8) ?DiffLine {
    if (range.start_point.column != 0) return null;
    if (std.mem.eql(u8, scope, "diff.plus")) return .inserted;
    if (std.mem.eql(u8, scope, "diff.minus")) return .removed;
    return null;
}

pub const Match = struct {
    begin: Cursor = Cursor{},
    end: Cursor = Cursor{},
    has_selection: bool = false,
    style: ?Widget.Theme.Style = null,

    const Type = enum {
        none,
        auto_find,
        find,
        highlight_references,
    };
    const List = std.ArrayList(?Self);
    const Self = @This();

    pub fn from_selection(sel: Selection) Self {
        return .{ .begin = sel.begin, .end = sel.end };
    }

    pub fn to_selection(self: *const Self) Selection {
        return .{ .begin = self.begin, .end = self.end };
    }

    pub fn from_pos(self: Self, root: Buffer.Root, metrics: Buffer.Metrics) Self {
        return from_selection(self.to_selection().from_pos(root, metrics));
    }

    fn nudge_insert(self: *Self, nudge: Buffer.Nudge) void {
        var sel = self.to_selection();
        sel.nudge_insert(nudge);
        self.begin = sel.begin;
        self.end = sel.end;
    }

    fn nudge_delete(self: *Self, nudge: Buffer.Nudge) bool {
        const was_empty = self.begin.eql(self.end);
        if (!self.begin.nudge_delete(nudge))
            return false;
        if (!self.end.nudge_delete(nudge))
            return false;
        return was_empty or !self.begin.eql(self.end);
    }
};

const WordDeletion = struct {
    match: Match,
    width: usize,
};

const FocusedLines = struct {
    first: usize,
    last: usize,
};

pub const CurSel = struct {
    cursor: Cursor = Cursor{},
    selection: ?Selection = null,

    const List = std.ArrayList(?Self);
    const Self = @This();

    pub inline fn invalid() Self {
        return .{ .cursor = Cursor.invalid() };
    }

    inline fn reset(self: *Self) void {
        self.* = .{};
    }

    pub fn enable_selection(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) *Selection {
        self.selection = self.to_selection(root, metrics);
        return if (self.selection) |*sel| sel else unreachable;
    }

    pub fn enable_selection_normal(self: *Self) *Selection {
        self.selection = self.to_selection_normal();
        return if (self.selection) |*sel| sel else unreachable;
    }

    fn to_selection(self: *const Self, root: Buffer.Root, metrics: Buffer.Metrics) Selection {
        return switch (tui.get_selection_style()) {
            .normal => self.to_selection_normal(),
            .inclusive => self.to_selection_inclusive(root, metrics),
        };
    }

    fn to_selection_normal(self: *const Self) Selection {
        return if (self.selection) |sel| sel else Selection.from_cursor(&self.cursor);
    }

    fn to_selection_inclusive(self: *const Self, root: Buffer.Root, metrics: Buffer.Metrics) Selection {
        return if (self.selection) |sel|
            sel
        else cod: {
            var sel = Selection.from_cursor(&self.cursor);
            sel.end.move_right(root, metrics) catch {};
            break :cod sel;
        };
    }

    pub fn disable_selection(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) void {
        switch (tui.get_selection_style()) {
            .normal => self.disable_selection_normal(),
            .inclusive => self.disable_selection_inclusive(root, metrics),
        }
    }

    pub fn disable_selection_normal(self: *Self) void {
        self.selection = null;
    }

    fn disable_selection_inclusive(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) void {
        if (self.selection) |sel| {
            if (!sel.is_reversed()) self.cursor.move_left(root, metrics) catch {};
            self.selection = null;
        }
    }

    pub fn check_selection(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) void {
        if (self.selection) |sel| if (sel.empty()) {
            self.disable_selection(root, metrics);
        };
    }

    fn expand_selection_to_line(self: *Self, root: Buffer.Root, metrics: Buffer.Metrics) *Selection {
        const sel = self.enable_selection(root, metrics);
        sel.normalize();
        sel.begin.move_begin();
        if (!(sel.end.row > sel.begin.row and sel.end.col == 0)) {
            sel.end.move_end(root, metrics);
            sel.end.move_right(root, metrics) catch {};
        }
        return sel;
    }

    fn selection_from_range(range: syntax.Range, root: Buffer.Root, metrics: Buffer.Metrics) Selection {
        return Selection.from_pos(.{
            .begin = .{ .row = range.start_point.row, .col = range.start_point.column },
            .end = .{ .row = range.end_point.row, .col = range.end_point.column },
        }, root, metrics);
    }

    pub fn selection_from_node(node: syntax.Node, root: Buffer.Root, metrics: Buffer.Metrics) Selection {
        return selection_from_range(node.getRange(), root, metrics);
    }

    fn select_node(self: *Self, node: syntax.Node, root: Buffer.Root, metrics: Buffer.Metrics) void {
        const sel = selection_from_node(node, root, metrics);
        self.selection = sel;
        self.cursor = sel.end;
    }

    fn select_parent_node(self: *Self, node: syntax.Node, root: Buffer.Root, metrics: Buffer.Metrics) error{NotFound}!syntax.Node {
        const parent = node.getParent();
        if (parent.isNull()) return error.NotFound;
        self.select_node(parent, root, metrics);
        return parent;
    }

    fn write(self: *const Self, writer: *std.Io.Writer) !void {
        try cbor.writeArrayHeader(writer, 2);
        try self.cursor.write(writer);
        if (self.selection) |sel| {
            try sel.write(writer);
        } else {
            try cbor.writeValue(writer, null);
        }
    }

    fn extract(self: *Self, iter: *[]const u8) !bool {
        var iter2 = iter.*;
        const len = cbor.decodeArrayHeader(&iter2) catch return false;
        if (len != 2) return false;
        if (!try self.cursor.extract(&iter2)) return false;
        var iter3 = iter2;
        if (try cbor.matchValue(&iter3, cbor.null_)) {
            iter2 = iter3;
        } else {
            iter3 = iter2;
            var sel: Selection = .{};
            if (!try sel.extract(&iter3)) return false;
            self.selection = sel;
            iter2 = iter3;
        }
        iter.* = iter2;
        return true;
    }

    fn nudge_insert(self: *Self, nudge: Buffer.Nudge) void {
        const sel = if (self.selection) |*sel_| sel_ else return self.cursor.nudge_insert(nudge);
        const at_end = self.cursor.eql(sel.end);
        const at_begin = self.cursor.eql(sel.begin);
        sel.nudge_insert(nudge);
        const edge = if (at_end) sel.end else if (at_begin) sel.begin else return self.cursor.nudge_insert(nudge);
        if (edge.eql(self.cursor)) return;
        self.cursor = .{ .row = edge.row, .col = edge.col, .target = edge.col };
    }

    fn nudge_delete(self: *Self, nudge: Buffer.Nudge) bool {
        if (self.selection) |*sel_|
            if (!sel_.nudge_delete(nudge))
                return false;
        return self.cursor.nudge_delete(nudge);
    }

    fn is_cursor_only(self: *const Self) bool {
        return if (self.selection) |sel| sel.empty() else true;
    }

    fn merge(self: *Self, other: Selection) bool {
        if (self.selection) |*sel_| {
            if (sel_.merge(other)) {
                self.cursor = sel_.end;
                return true;
            }
        }
        return self.cursor.within(other);
    }
};

pub const TriggerEvent = enum {
    insert,
    delete,
};

pub const TriggerSymbol = struct {
    char: u8,
    command: command.ID,

    pub fn cborEncode(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try cbor.writeArrayHeader(writer, 2);
        try cbor.writeValue(writer, self.char);
        try cbor.writeValue(writer, command.get_name(self.command));
    }

    pub fn cborExtract(self: *@This(), iter: *[]const u8) cbor.Error!bool {
        var command_name: []const u8 = undefined;
        if (try cbor.matchValue(iter, .{ cbor.extract(&self.char), cbor.extract(&command_name) })) {
            self.command = command.get_id(command_name) orelse command.ID_unknown;
            return true;
        }
        return false;
    }
};

pub const Diagnostic = struct {
    source: []const u8,
    code: []const u8,
    message: []const u8,
    severity: i32,
    sel: Selection,
    rendered: []const u8,
    related: []const u8,
    code_href: []const u8,

    fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        allocator.free(self.code);
        allocator.free(self.message);
        allocator.free(self.rendered);
        allocator.free(self.related);
        allocator.free(self.code_href);
    }

    fn contains(self: *const Diagnostic, pos: Cursor) bool {
        var sel = self.sel;
        sel.normalize();
        if (sel.empty()) sel.end.col += 1;
        return pos.within(sel);
    }

    pub const Severity = enum { Error, Warning, Information, Hint };
    pub fn get_severity(self: Diagnostic) Severity {
        return to_severity(self.severity);
    }

    pub fn to_severity(sev: i32) Severity {
        return switch (sev) {
            1 => .Error,
            2 => .Warning,
            3 => .Information,
            4 => .Hint,
            else => .Error,
        };
    }
};

pub const Editor = struct {
    const SelectMode = enum {
        char,
        word,
        line,
    };
    const Self = @This();
    pub const Target = Self;

    allocator: Allocator,
    plane: Plane,
    metrics: Buffer.Metrics,
    logger: log.Logger,

    file_path: ?[]const u8,
    buffer: ?*Buffer,
    buffer_manager: *Buffer.Manager,
    pause_undo: bool = false,
    pause_undo_root: ?Buffer.Root = null,

    cursels: CurSel.List = .empty,
    cursels_saved: CurSel.List = .empty,
    cursels_tabstops: std.ArrayList([]CurSel) = .empty,
    selection_mode: SelectMode = .char,
    selection_drag_initial: ?Selection = null,
    target_column: ?Cursor = null,
    filter_: ?struct {
        arg0: ?[]const u8,
        before_root: Buffer.Root,
        work_root: Buffer.Root,
        begin: Cursor,
        pos: CurSel,
        old_primary: CurSel,
        old_primary_reversed: bool,
        whole_file: ?std.ArrayList(u8),
        bytes: usize = 0,
        chunks: usize = 0,
        eol_mode: Buffer.EolMode = .lf,
        utf8_sanitized: bool = false,
        no_changes: bool = false,
    } = null,
    matches: Match.List = .empty,
    match_token: usize = 0,
    match_done_token: usize = 0,
    match_type: Match.Type = .none,
    last_find_query: ?[]const u8 = null,
    last_find_query_match_type: Match.Type = .none,
    last_find_query_find_mode: Buffer.FindMode = .exact,
    find_mode: ?Buffer.FindMode = null,
    find_history: ?std.ArrayList([]const u8) = null,
    find_operation: ?enum { goto_next_match, goto_prev_match } = null,
    highlight_references_state: enum { adding, done } = .done,
    highlight_references_pending: Match.List = .empty,
    cursor_focus_override: bool = false,
    jump_labels_: []const jump_labels.Label = &.{},
    jump_label_prefix: ?u8 = null,

    prefix_buf: [8]u8 = undefined,
    prefix: []const u8 = &[_]u8{},

    view: View = View{},
    handlers: EventHandler.List,
    scroll_anim: ScrollAnimation = .{},
    scroll_layer: ?ScrollLayer = null,
    scroll_px_rest: f32 = 0,
    hscroll_anim: ScrollAnimation = .{},
    hscroll_px_rest: f32 = 0,
    view_px: struct { usize, usize } = .{ 0, 0 },

    render_whitespace: WhitespaceMode,
    indent_size: usize,
    tab_width: usize,
    indent_mode: IndentMode,
    trim_trailing_whitespace_on_save: bool,
    final_newline_on_save: FinalNewlineMode,
    value_sources: ValueSources = .{},
    eol_mode: Buffer.EolMode = .lf,
    reflow_width: ?usize = null,

    last: struct {
        root: ?Buffer.Root = null,
        primary: CurSel = CurSel.invalid(),
        view: View = View.invalid(),
        lines: usize = 0,
        matches: usize = 0,
        cursels: usize = 0,
        dirty: bool = false,
        file_state: Buffer.FileState = .in_sync,
        eol_mode: Buffer.EolMode = .lf,
        utf8_sanitized: bool = false,
        indent_mode: IndentMode = .auto,
    } = .{},

    file_type: ?file_type_config = null,
    syntax: ?*syntax = null,
    syntax_no_render: bool = false,
    syntax_report_timing: bool = false,
    syntax_refresh_full: bool = false,
    syntax_last_rendered_root: ?Buffer.Root = null,
    syntax_incremental_reparse: bool = false,
    syntax_worker: ?syntax_worker.Worker = null,
    syntax_job: ?SyntaxJob = null,

    insert_triggers: std.ArrayList(TriggerSymbol) = .empty,
    delete_triggers: std.ArrayList(TriggerSymbol) = .empty,

    style_cache: ?StyleCache = null,
    style_cache_theme: []const u8 = "",

    diagnostics: std.ArrayList(Diagnostic) = .empty,
    diag_errors: usize = 0,
    diag_warnings: usize = 0,
    diag_info: usize = 0,
    diag_hints: usize = 0,
    info_box_layer: ?*tui.WidgetLayerBox = null,
    info_box_state: ?struct {
        range: Match,
        visible: bool,
    } = null,
    hover_request: ?Cursor = null,
    diagnostic_hover_pending: ?Cursor = null,
    file_link_highlight: ?Match = null,

    hover_pos: ?HoverPos = null,
    last_hover_pos: ?HoverPos = null,

    completions: CompletionState = .empty,
    completions_reply: ?command.Reply = null,
    completions_request: CompletionRequest = .{},
    completions_refresh_pending: bool = false,
    completions_refine_pending: bool = false,
    completions_timer: ?tp.Cancellable = null,
    completions_indicator_timer: ?tp.Cancellable = null,
    completions_pending_sent: enum { none, tags } = .none,
    code_actions: struct {
        token: u32 = 0,
        root: usize = 0,
        entries: ?[]const u8 = null,
        only: []const u8 = &.{},
        then: enum { keep, apply_preferred, open_menu, fill_submenu } = .keep,
        menu: ?*CodeActionMenu = null,
    } = .{},
    code_action_indicator: struct {
        token: u32 = 0,
        root: usize = 0,
        sel: Selection = .{},
        row: usize = 0,
        mode: CodeActionIndicatorMode = .default,
        state: enum { unknown, pending, none, available } = .unknown,
    } = .{},
    completion_resolve: struct {
        token: u32 = 0,
        text_edits: ?[]const u8 = null,
        apply_on_arrival: bool = false,
    } = .{},

    changes: std.ArrayList(Diff) = .empty,
    word_changes: Match.List = .empty,
    word_deletions: std.ArrayList(?WordDeletion) = .empty,
    focused_lines: ?FocusedLines = null,

    checked_formatter: bool = false,
    formatter: ?[]const []const u8 = null,
    enable_format_on_save: bool,

    restored_state: bool = false,

    need_save_after_filter: ?struct {
        then: ?cbor.Raw = null,
        overwrite: Buffer.Manager.Overwrite = .check,
    } = null,

    const HoverPos = struct { row: usize, col: usize };

    pub const CompletionSource = union(enum) {
        lsp,
        pushed,
        provider: CompletionProviders.Id,

        pub fn tag(self: CompletionSource) []const u8 {
            return switch (self) {
                .lsp => tui.server_icon,
                .pushed => "",
                .provider => |id| if (get_provider(id)) |p| p.tag else "",
            };
        }

        pub fn priority(self: CompletionSource) i32 {
            return switch (self) {
                .lsp, .pushed => 0,
                .provider => |id| if (get_provider(id)) |p| p.priority else 0,
            };
        }

        fn get_provider(id: CompletionProviders.Id) ?*const CompletionProviders.Provider {
            const mv = tui.mainview() orelse return null;
            return mv.completion_providers.get(id);
        }
    };
    pub const CompletionUpdate = enum { new, merge };
    pub const CompletionIndicator = enum { delayed, visible };
    const completion_indicator_delay_us = 500 * std.time.us_per_ms;

    pub const CompletionItemSource = union(enum) {
        lsp,
        pushed: usize,
        provider: struct { id: CompletionProviders.Id, index: usize },

        pub fn of(item: cbor.Raw) CompletionItemSource {
            var index: usize = 0;
            if (cbor.match(item.bytes, cbor.extract(&index)) catch false) return .{ .pushed = index };
            var id: CompletionProviders.Id = 0;
            if (cbor.match(item.bytes, .{ cbor.extract(&id), cbor.extract(&index) }) catch false)
                return .{ .provider = .{ .id = id, .index = index } };
            return .lsp;
        }

        pub fn source(self: CompletionItemSource) CompletionSource {
            return switch (self) {
                .lsp => .lsp,
                .pushed => .pushed,
                .provider => |p| .{ .provider = p.id },
            };
        }
    };

    const CompletionBucket = struct {
        source: CompletionSource,
        data: std.ArrayList(u8) = .empty,
        count: usize = 0,
        is_incomplete: bool = false,
        done: bool = false,
        stale: bool = false,

        pub fn refill(self: *@This()) void {
            if (!self.stale) return;
            self.stale = false;
            self.data.clearRetainingCapacity();
            self.count = 0;
        }
    };

    const CompletionState = struct {
        buckets: std.ArrayList(CompletionBucket) = .empty,
        row: usize = 0,
        col: usize = 0,

        const empty: @This() = .{};

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.buckets.items) |*b| b.data.deinit(allocator);
            self.buckets.deinit(allocator);
            self.* = .empty;
        }

        pub fn clone(self: *const @This(), allocator: std.mem.Allocator) error{OutOfMemory}!@This() {
            var result: @This() = .{ .row = self.row, .col = self.col };
            errdefer result.deinit(allocator);
            try result.buckets.ensureTotalCapacity(allocator, self.buckets.items.len);
            for (self.buckets.items) |b| {
                var data = try b.data.clone(allocator);
                errdefer data.deinit(allocator);
                result.buckets.appendAssumeCapacity(.{ .source = b.source, .data = data, .count = b.count, .is_incomplete = b.is_incomplete, .done = b.done, .stale = b.stale });
            }
            return result;
        }

        pub fn add_bucket(self: *@This(), allocator: std.mem.Allocator, source: CompletionSource) error{OutOfMemory}!*CompletionBucket {
            const new = try self.buckets.addOne(allocator);
            new.* = .{ .source = source };
            return new;
        }

        pub fn bucket(self: *@This(), source: CompletionSource) ?*CompletionBucket {
            for (self.buckets.items) |*b| if (std.meta.eql(b.source, source)) return b;
            return null;
        }

        pub fn is_done(self: *const @This()) bool {
            for (self.buckets.items) |b| if (!b.done) return false;
            return true;
        }

        pub fn has_incomplete(self: *const @This()) bool {
            for (self.buckets.items) |b| if (b.is_incomplete) return true;
            return false;
        }

        pub fn is_empty(self: *const @This()) bool {
            for (self.buckets.items) |b| if (b.data.items.len > 0) return false;
            return true;
        }

        pub fn tag_cols(self: *const @This()) usize {
            var sources: usize = 0;
            var width: usize = 0;
            for (self.buckets.items) |b| if (b.data.items.len > 0) {
                sources += 1;
                width = @max(width, tui.egc_chunk_width(b.source.tag(), 0, 1));
            };
            return if (sources > 1) width else 0;
        }

        pub fn is_pushed(self: *const @This()) bool {
            if (self.buckets.items.len == 0) return false;
            for (self.buckets.items) |b| if (b.source != .pushed) return false;
            return true;
        }

        pub fn dupe_items(self: *const @This(), allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
            var items: std.ArrayList(u8) = .empty;
            errdefer items.deinit(allocator);
            for (self.buckets.items) |b| try items.appendSlice(allocator, b.data.items);
            return items.toOwnedSlice(allocator);
        }

        pub fn iterator(self: *const @This()) Iterator {
            return .{ .buckets = self.buckets.items };
        }

        pub const Iterator = struct {
            buckets: []const CompletionBucket,
            next_bucket: usize = 0,
            iter: []const u8 = &.{},

            pub fn next(self: *Iterator) cbor.Error!?[]const u8 {
                while (self.iter.len == 0) {
                    if (self.next_bucket >= self.buckets.len) return null;
                    self.iter = self.buckets[self.next_bucket].data.items;
                    self.next_bucket += 1;
                }
                var item: []const u8 = undefined;
                if (!try cbor.matchValue(&self.iter, cbor.extract_cbor(&item))) return error.InvalidType;
                return item;
            }
        };
    };

    var last_completion_token: u32 = 0;

    const CompletionRequest = struct {
        pending: ?struct { token: u32, state: CompletionState, shown: bool = false, indicator: CompletionIndicator = .delayed } = null,

        pub fn next_token(last: *u32) u32 {
            last.* +%= 1;
            if (last.* == 0) last.* = 1;
            return last.*;
        }

        pub fn is_pending(self: *const @This()) ?*const CompletionState {
            return if (self.pending) |*p| &p.state else null;
        }

        pub fn start(self: *@This(), allocator: std.mem.Allocator, token: u32, row: usize, col: usize) error{OutOfMemory}!void {
            self.deinit(allocator);
            var state: CompletionState = .{ .row = row, .col = col };
            errdefer state.deinit(allocator);
            _ = try state.add_bucket(allocator, .lsp);
            self.pending = .{ .token = token, .state = state };
        }

        pub fn start_refine(self: *@This(), allocator: std.mem.Allocator, token: u32, row: usize, col: usize, shown: *const CompletionState) error{OutOfMemory}!void {
            self.deinit(allocator);
            var state = try shown.clone(allocator);
            errdefer state.deinit(allocator);
            state.row = row;
            state.col = col;
            for (state.buckets.items) |*b| if (b.is_incomplete) {
                b.is_incomplete = false;
                b.done = false;
                b.stale = true;
            };
            self.pending = .{ .token = token, .state = state, .shown = true };
        }

        pub fn get(self: *@This(), token: u32) ?*CompletionState {
            const p = if (self.pending) |*p| p else return null;
            return if (p.token == token) &p.state else null;
        }

        pub fn publish(self: *@This(), allocator: std.mem.Allocator, token: u32) error{OutOfMemory}!?struct { CompletionState, CompletionUpdate } {
            const p = if (self.pending) |*p| p else return null;
            if (p.token != token) return null;
            const kind: CompletionUpdate = if (p.shown) .merge else .new;
            if (p.state.is_done()) {
                const state = p.state;
                self.pending = null;
                return .{ state, kind };
            }
            if (p.state.is_empty()) return null;
            p.shown = true;
            return .{ try p.state.clone(allocator), kind };
        }

        pub fn is_shown(self: *const @This()) bool {
            const p = if (self.pending) |*p| p else return false;
            return p.shown;
        }

        pub fn owns(self: *const @This(), token: u32) bool {
            const p = if (self.pending) |*p| p else return false;
            return p.token == token;
        }

        pub fn finish(self: *@This(), token: u32) ?CompletionState {
            const state = (self.get(token) orelse return null).*;
            self.pending = null;
            return state;
        }

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.pending) |*p| p.state.deinit(allocator);
            self.pending = null;
        }
    };

    const StyleCache = std.AutoHashMap(usize, ?Widget.Theme.Token);

    const Context = command.Context;
    const Meta = command.Metadata;
    const Result = command.Result;

    pub fn update_meta(self: *const Self) void {
        var meta: std.Io.Writer.Allocating = .init(self.allocator);
        defer meta.deinit();
        if (self.buffer) |_| self.write_state(&meta.writer) catch {};
        if (self.buffer) |p| p.set_meta(meta.written()) catch {};
    }

    pub fn has_secondary_cursors(self: *const Self) bool {
        var count: usize = 0;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |_| {
            count += 1;
            if (count > 1) return true;
        };
        return false;
    }

    fn count_cursels(self: *const Self) usize {
        var count: usize = 0;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |_| {
            count += 1;
        };
        return count;
    }

    fn count_cursels_saved(self: *const Self) usize {
        var count: usize = 0;
        for (self.cursels_saved.items) |*cursel_| if (cursel_.*) |_| {
            count += 1;
        };
        return count;
    }

    fn cancel_all_tabstops(self: *Self) void {
        for (self.cursels_tabstops.items) |ts_list| self.allocator.free(ts_list);
        self.cursels_tabstops.clearRetainingCapacity();
    }

    fn pop_tabstop(self: *Self) bool {
        if (self.cursels_tabstops.items.len == 0) return false;

        const tabstops = self.cursels_tabstops.toOwnedSlice(self.allocator) catch return false;
        defer {
            self.allocator.free(tabstops[0]);
            self.allocator.free(tabstops);
        }

        self.cancel_all_matches();
        self.cancel_all_selections();
        self.cursels.clearRetainingCapacity();

        for (tabstops[0]) |cursel| {
            (self.cursels.addOne(self.allocator) catch return false).* = cursel;
            if (builtin.mode == .debug)
                self.logger.print("pop tabstop 1 of {}", .{tabstops.len});
        }
        for (tabstops[1..]) |tabstop| (self.cursels_tabstops.addOne(self.allocator) catch return false).* = tabstop;

        return true;
    }

    pub fn write_state(self: *const Self, writer: *std.Io.Writer) !void {
        try cbor.writeArrayHeader(writer, 18);
        try cbor.writeValue(writer, self.file_path orelse "");
        try cbor.writeValue(writer, self.last_find_query orelse "");
        try cbor.writeValue(writer, self.enable_format_on_save);
        try cbor.writeValue(writer, self.indent_size);
        try cbor.writeValue(writer, self.tab_width);
        try cbor.writeValue(writer, self.indent_mode);
        try cbor.writeValue(writer, self.reflow_width);
        try cbor.writeValue(writer, self.syntax_no_render);
        try cbor.writeValue(writer, self.insert_triggers.items);
        try cbor.writeValue(writer, self.delete_triggers.items);
        if (self.find_history) |history| {
            try cbor.writeArrayHeader(writer, history.items.len);
            for (history.items) |item|
                try cbor.writeValue(writer, item);
        } else {
            try cbor.writeArrayHeader(writer, 0);
        }
        var view = self.view;
        view.row = self.scroll_anim.dest().cell;
        try view.write(writer);

        try write_cursels(writer, self.cursels.items);
        try cbor.writeValue(writer, self.last_find_query_find_mode);
        try cbor.writeValue(writer, self.find_mode);
        try cbor.writeValue(writer, self.trim_trailing_whitespace_on_save);
        try cbor.writeValue(writer, self.final_newline_on_save);
        const source_names = @typeInfo(ValueSources).@"struct".field_names;
        try cbor.writeArrayHeader(writer, source_names.len);
        inline for (source_names) |name|
            try cbor.writeValue(writer, @field(self.value_sources, name));
    }

    fn extract_value_state(self: *Self, state: []const u8) !void {
        var iter = state;
        if (try cbor.decodeArrayHeader(&iter) < 18) return;
        for (0..15) |_| try cbor.skipValue(&iter);
        var trim_trailing_whitespace_on_save: bool = undefined;
        var final_newline_on_save: FinalNewlineMode = undefined;
        if (!try cbor.matchValue(&iter, cbor.extract(&trim_trailing_whitespace_on_save)))
            return error.RestoreStateMatch;
        if (!try cbor.matchValue(&iter, cbor.extract(&final_newline_on_save)))
            return error.RestoreStateMatch;
        var sources: ValueSources = .{};
        const source_names = @typeInfo(ValueSources).@"struct".field_names;
        if (try cbor.decodeArrayHeader(&iter) != source_names.len)
            return error.RestoreStateMatch;
        inline for (source_names) |name|
            if (!try cbor.matchValue(&iter, cbor.extract(&@field(sources, name))))
                return error.RestoreStateMatch;
        self.value_sources.indent_mode = sources.indent_mode;
        self.value_sources.indent_size = sources.indent_size;
        self.value_sources.tab_width = sources.tab_width;
        if (sources.trim_trailing_whitespace_on_save != .config) {
            self.trim_trailing_whitespace_on_save = trim_trailing_whitespace_on_save;
            self.value_sources.trim_trailing_whitespace_on_save = sources.trim_trailing_whitespace_on_save;
        }
        if (sources.final_newline_on_save != .config) {
            self.final_newline_on_save = final_newline_on_save;
            self.value_sources.final_newline_on_save = sources.final_newline_on_save;
        }
    }

    fn write_cursels(writer: *std.Io.Writer, cursels: []const ?CurSel) !void {
        var count: usize = 0;
        for (cursels) |cursel| if (cursel) |_| {
            count += 1;
        };
        try cbor.writeArrayHeader(writer, count);
        for (cursels) |*cursel_| if (cursel_.*) |*cursel| {
            try cursel.write(writer);
        };
    }

    fn extract_cursels(allocator: Allocator, cursels_cbor: []const u8, cursels: *CurSel.List) !void {
        var iter = cursels_cbor;
        var len = cbor.decodeArrayHeader(&iter) catch return error.RestoreCurSels;
        while (len > 0) : (len -= 1) {
            var cursel: CurSel = .{};
            if (!(cursel.extract(&iter) catch false)) break;
            (try cursels.addOne(allocator)).* = cursel;
        }
    }

    fn state_cursels(state: []const u8) !?[]const u8 {
        var cursels_cbor: []const u8 = undefined;
        if (!try cbor.match(state, .{
            tp.any, // file_path
            tp.any, // last_find_query
            tp.any, // enable_format_on_save
            tp.any, // indent_size
            tp.any, // tab_width
            tp.any, // indent_mode
            tp.any, // reflow_width
            tp.any, // syntax_no_render
            tp.any, // insert_triggers
            tp.any, // delete_triggers
            tp.any, // find_history
            tp.any, // view
            tp.extract_cbor(&cursels_cbor),
            tp.any, // last_find_query_find_mode
            tp.any, // find_mode
        })) return null;
        return cursels_cbor;
    }

    pub fn extract_state(self: *Self, iter: *[]const u8, comptime op: Buffer.ExtractStateOperation, now: std.Io.Timestamp) !void {
        self.restored_state = true;
        var file_path: []const u8 = undefined;
        var view_cbor: []const u8 = undefined;
        var cursels_cbor: []const u8 = undefined;
        var last_find_query: []const u8 = undefined;
        var insert_triggers: []TriggerSymbol = undefined;
        var delete_triggers: []TriggerSymbol = undefined;
        var find_history: []const u8 = undefined;
        const state = iter.*;
        if (!try cbor.matchValue(iter, .{
            tp.extract(&file_path),
            tp.extract(&last_find_query),
            tp.extract(&self.enable_format_on_save),
            tp.extract(&self.indent_size),
            tp.extract(&self.tab_width),
            tp.extract(&self.indent_mode),
            tp.extract(&self.reflow_width),
            tp.extract(&self.syntax_no_render),
            cbor.extractAlloc(&insert_triggers, self.allocator),
            cbor.extractAlloc(&delete_triggers, self.allocator),
            tp.extract_cbor(&find_history),
            tp.extract_cbor(&view_cbor),
            tp.extract_cbor(&cursels_cbor),
            tp.extract(&self.last_find_query_find_mode),
            tp.extract(&self.find_mode),
            cbor.more,
        }))
            return error.RestoreStateMatch;
        try self.extract_value_state(state);
        self.clear_event_triggers();
        self.insert_triggers = .fromOwnedSlice(insert_triggers);
        self.delete_triggers = .fromOwnedSlice(delete_triggers);
        self.refresh_tab_width();
        if (op == .open_file)
            try self.open(file_path);
        if (self.last_find_query) |old| self.allocator.free(old);
        self.last_find_query = if (last_find_query.len > 0) try self.allocator.dupe(u8, last_find_query) else null;
        const rows = self.view.rows;
        const cols = self.view.cols;
        if (!try self.view.extract(&view_cbor))
            return error.RestoreView;
        self.scroll_anim.jump_to(.at(self.view.row));
        self.view.rows = rows;
        self.view.cols = cols;

        if (cursels_cbor.len > 0)
            self.clear_all_cursors();
        try extract_cursels(self.allocator, cursels_cbor, &self.cursels);

        var len = cbor.decodeArrayHeader(&find_history) catch return error.RestoreFindHistory;
        while (len > 0) : (len -= 1) {
            var value: []const u8 = undefined;
            if (!(cbor.matchValue(&find_history, cbor.extract(&value)) catch return error.RestoreFindHistory))
                return error.RestoreFindHistory;
            self.push_find_history(value);
        }
        if (tui.config().follow_cursor_on_buffer_switch)
            self.clamp(now);
    }

    fn init(self: *Self, allocator: Allocator, n: Plane, buffer_manager: *Buffer.Manager, now: std.Io.Timestamp) void {
        const logger = log.logger("editor");
        const tab_width = tui.get_tab_width();
        const indent_mode = tui.config().indent_mode;
        const indent_size = if (indent_mode == .tabs) tab_width else tui.config().indent_size;
        self.* = Self{
            .allocator = allocator,
            .plane = n,
            .indent_size = indent_size,
            .tab_width = tab_width,
            .indent_mode = indent_mode,
            .metrics = self.plane.metrics(tab_width),
            .logger = logger,
            .file_path = null,
            .buffer = null,
            .buffer_manager = buffer_manager,
            .handlers = EventHandler.List.init(allocator),
            .scroll_anim = .{ .last_glide_us = now.toMicroseconds() },
            .enable_format_on_save = tui.config().enable_format_on_save,
            .trim_trailing_whitespace_on_save = tui.config().trim_trailing_whitespace_on_save,
            .final_newline_on_save = tui.config().final_newline_on_save,
            .render_whitespace = tui.config().whitespace_mode,
        };
        self.add_default_symbol_triggers();
    }

    fn deinit(self: *Self) void {
        if (self.scroll_layer) |*sl| sl.deinit();
        var meta: std.Io.Writer.Allocating = .init(self.allocator);
        defer meta.deinit();
        if (self.buffer) |_| self.write_state(&meta.writer) catch {};
        if (self.info_box_layer) |layer| layer.deinit(self.allocator);
        for (self.diagnostics.items) |*d| d.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        self.reset_completion_resolve();
        self.clear_code_actions();
        if (self.code_actions.menu) |menu| menu.destroy(self.allocator);
        self.completion_closed();
        self.completions.deinit(self.allocator);
        self.end_completion_request();
        self.changes.deinit(self.allocator);
        self.word_changes.deinit(self.allocator);
        self.word_deletions.deinit(self.allocator);
        self.clear_event_triggers();
        self.filter_deinit();
        if (self.syntax) |syn| syn.destroy();
        if (self.syntax_worker) |*worker| worker.deinit();
        self.cancel_all_tabstops();
        self.cursels.deinit(self.allocator);
        self.cursels_saved.deinit(self.allocator);
        self.matches.deinit(self.allocator);
        if (self.last_find_query) |query| self.allocator.free(query);
        if (self.find_history) |*history| {
            for (history.items) |query| self.allocator.free(query);
            history.deinit(self.allocator);
        }
        self.highlight_references_pending.deinit(self.allocator);
        self.clear_jump_labels();
        self.handlers.deinit();
        self.logger.deinit();
        if (self.buffer) |p| self.retire_buffer(p, meta.written());
        if (self.style_cache) |*cache| cache.deinit();
        if (self.file_path) |file_path| self.allocator.free(file_path);
    }

    pub fn need_render(_: *Self) void {
        Widget.need_render();
    }

    pub fn buf_for_update(self: *Self) error{ Stop, OutOfMemory }!*const Buffer {
        if (!self.pause_undo) {
            self.cursels_saved.clearAndFree(self.allocator);
            self.cursels_saved = try self.cursels.clone(self.allocator);
        }
        return self.buffer orelse error.Stop;
    }

    pub fn clear_word_changes(self: *Self) void {
        self.word_changes.clearRetainingCapacity();
        self.word_deletions.clearRetainingCapacity();
    }

    pub fn add_word_deletion(self: *Self, row: usize, point: usize, text: []const u8) error{OutOfMemory}!void {
        const root = self.buf_root() catch return;
        const match: Match = .from_pos(.{ .begin = .{ .row = row, .col = point }, .end = .{ .row = row, .col = point } }, root, self.metrics);
        const width = self.metrics.egc_chunk_width(self.metrics, text, match.begin.col);
        (try self.word_deletions.addOne(self.allocator)).* = .{ .match = match, .width = width };
    }

    pub fn add_word_change(self: *Self, row: usize, begin: usize, end: usize) error{OutOfMemory}!void {
        const root = self.buf_root() catch return;
        const match: Match = .{ .begin = .{ .row = row, .col = begin }, .end = .{ .row = row, .col = end } };
        (try self.word_changes.addOne(self.allocator)).* = match.from_pos(root, self.metrics);
    }

    pub fn buf_root(self: *const Self) error{Stop}!Buffer.Root {
        return if (self.buffer) |p| p.root else error.Stop;
    }

    fn buf_eol_mode(self: *const Self) error{Stop}!Buffer.EolMode {
        return if (self.buffer) |p| p.file_eol_mode else error.Stop;
    }

    fn buf_utf8_sanitized(self: *const Self) error{Stop}!bool {
        return if (self.buffer) |p| p.file_utf8_sanitized else error.Stop;
    }

    fn buf_a(self: *const Self) error{Stop}!Allocator {
        return if (self.buffer) |p| p.allocator else error.Stop;
    }

    pub fn get_current_root(self: *const Self) ?Buffer.Root {
        return if (self.buffer) |p| p.root else null;
    }

    fn draw_rows(self: *const Self) usize {
        return self.plane.dim_y();
    }

    fn draw_cols(self: *const Self) usize {
        return self.plane.dim_x();
    }

    pub fn handle_resize(self: *Self, pos: Widget.Box) void {
        self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
        self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
        self.view.rows = pos.full_rows(self.plane.cell_y());
        self.view.cols = pos.w;
        const cw: usize = @intCast(@max(1, self.plane.cell_x()));
        const ch: usize = @intCast(@max(1, self.plane.cell_y()));
        self.view_px = if (pos.frame.is_set())
            .{ @intCast(@max(0, pos.frame.w)), @intCast(@max(0, pos.frame.h)) }
        else
            .{ pos.w * cw, pos.h * ch };
    }

    pub fn content_geometry(self: *const Self) MouseEvent.Geometry {
        if (self.scroll_layer) |*sl| return sl.geometry(&self.plane);
        return self.plane.mouse_geometry();
    }

    pub fn scroll_offset(self: *const Self) u16 {
        return self.scroll_anim.pos.offset;
    }

    pub fn submit_content(self: *Self, parent: ?Layer.Handle) void {
        const sl = if (self.scroll_layer) |*sl| sl else return;
        sl.submit(&self.plane, .{ .row = 0, .col = 0, .xoffset = self.hscroll_anim.pos.offset, .yoffset = self.scroll_offset() }, self.view_px, .{ .parent = parent });
    }

    pub fn update_scrollbar(self: *const Self, sb: *scrollbar_v) void {
        const cell_h = self.scroll_cell_h();
        if (cell_h <= 1) return;
        const root = self.buf_root() catch return;
        const view_h: usize = if (self.view_px[1] > 0) self.view_px[1] else @as(usize, self.view.rows) * cell_h;
        sb.set(@intCast(root.lines() * cell_h), @intCast(view_h), @intCast(@max(0, self.scroll_anim.pos.to_px(cell_h))));
    }

    fn scroll_cell_h(self: *const Self) u16 {
        return if (self.scroll_layer != null) tui.scroll_cell_size().h else 1;
    }

    fn scroll_cell_w(self: *const Self) u16 {
        return if (self.scroll_layer != null) tui.scroll_cell_size().w else 1;
    }

    fn sync_scroll_anims(self: *Self) void {
        if (!self.scroll_anim.animating() and self.scroll_anim.pos.cell != self.view.row)
            self.scroll_anim.jump_to(.at(self.view.row));
        if (!self.hscroll_anim.animating() and self.hscroll_anim.pos.cell != self.view.col)
            self.hscroll_anim.jump_to(.at(self.view.col));
    }

    fn max_view_col(self: *const Self) usize {
        const buffer = self.buffer orelse return 0;
        return self.view.max_col(buffer);
    }

    pub fn scroll_by_px_x(self: *Self, delta: f32) void {
        self.sync_scroll_anims();
        const cell_w = self.scroll_cell_w();
        const total = delta + self.hscroll_px_rest;
        const whole = @round(total);
        self.hscroll_px_rest = total - whole;
        const max = ScrollAnimation.Pos.at(self.max_view_col()).to_px(cell_w);
        const px = std.math.clamp(self.hscroll_anim.pos.to_px(cell_w) + @as(i64, @intFromFloat(whole)), 0, max);
        self.hscroll_anim.jump_to(ScrollAnimation.Pos.from_px(px, cell_w));
        self.view.col = self.hscroll_anim.pos.cell;
        tui.need_render(@src());
    }

    fn glide_cols(self: *Self, direction: enum { left, right }, n: usize) void {
        self.sync_scroll_anims();
        var dest = self.view;
        dest.col = self.hscroll_anim.dest().cell;
        switch (direction) {
            .left => dest.move_left(n) catch {},
            .right => if (self.buffer) |buffer| dest.move_right(buffer, n) catch {},
        }
        self.hscroll_anim.glide_to(.at(dest.col), tui.scroll_animation_timing());
        tui.need_render(@src());
    }

    fn max_view_row(self: *Self) usize {
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        const root = self.buf_root() catch return 0;
        return if (root.lines() <= scroll_cursor_min_border_distance) 0 else root.lines() - scroll_cursor_min_border_distance;
    }

    fn jump_to_px(self: *Self, px: i64) void {
        self.sync_scroll_anims();
        const cell_h = self.scroll_cell_h();
        const max = ScrollAnimation.Pos.at(self.max_view_row()).to_px(cell_h);
        self.scroll_anim.jump_to(ScrollAnimation.Pos.from_px(std.math.clamp(px, 0, max), cell_h));
        self.view.row = self.scroll_anim.pos.cell;
        tui.need_render(@src());
    }

    pub fn scroll_by_px(self: *Self, delta: f32) void {
        const total = delta + self.scroll_px_rest;
        const whole = @round(total);
        self.scroll_px_rest = total - whole;
        self.jump_to_px(self.scroll_anim.pos.to_px(self.scroll_cell_h()) + @as(i64, @intFromFloat(whole)));
    }

    pub fn scroll_to_fraction(self: *Self, fraction: f64) void {
        const lines = (self.buf_root() catch return).lines();
        const max: f64 = @floatFromInt(ScrollAnimation.Pos.at(lines -| self.view.rows).to_px(self.scroll_cell_h()));
        self.jump_to_px(@intFromFloat(@round(std.math.clamp(fraction, 0, 1) * max)));
    }

    fn open(self: *Self, file_path: []const u8, now: std.Io.Timestamp) !void {
        const buffer: *Buffer = blk: {
            const frame = tracy.initZone(@src(), .{ .name = "open_file" });
            defer frame.deinit();
            break :blk try self.buffer_manager.open_file(file_path, now);
        };
        return self.open_buffer(file_path, buffer, null, now);
    }

    fn open_scratch(self: *Self, file_path: []const u8, content: []const u8, file_type: ?[]const u8, now: std.Io.Timestamp) !void {
        const buffer: *Buffer = blk: {
            const frame = tracy.initZone(@src(), .{ .name = "open_scratch" });
            defer frame.deinit();
            break :blk try self.buffer_manager.open_scratch(file_path, content, now);
        };
        return self.open_buffer(file_path, buffer, file_type, now);
    }

    fn set_file_path(self: *Self, file_path: []const u8) error{OutOfMemory}!void {
        const new = try self.allocator.dupe(u8, file_path);
        if (self.file_path) |old| self.allocator.free(old);
        self.file_path = new;
    }

    fn open_buffer(self: *Self, file_path: []const u8, new_buf: *Buffer, file_type_: ?[]const u8, now: std.Io.Timestamp) !void {
        const frame = tracy.initZone(@src(), .{ .name = "open_buffer" });
        defer frame.deinit();
        errdefer self.retire_buffer(new_buf, null);
        self.cancel_all_selections();
        self.get_primary().reset();
        try self.set_file_path(file_path);
        if (self.buffer) |_| try self.close();
        self.focused_lines = null;
        self.buffer = new_buf;
        try self.buffer_manager.add_listener(new_buf, self.buffer_listener());
        const file_type = file_type_ orelse new_buf.file_type_name;
        const buffer_meta = if (self.buffer) |buffer| buffer.get_meta() else null;

        const content = new_buf.store_to_string_cached(new_buf.root, new_buf.file_eol_mode);

        self.syntax = syntax: {
            const lang_override = file_type orelse tp.env.get().str("language");

            self.file_type = blk: {
                const frame_ = tracy.initZone(@src(), .{ .name = "guess" });
                defer frame_.deinit();
                break :blk if (lang_override.len > 0)
                    try file_type_config.get(lang_override)
                else
                    file_type_config.guess_file_type(self.file_path, content);
            };
            self.checked_formatter = false;
            self.formatter = null;

            const syn = blk: {
                const frame_ = tracy.initZone(@src(), .{ .name = "create" });
                defer frame_.deinit();
                break :blk if (syntax_in_background(new_buf.root))
                    null
                else if (self.file_type) |ft|
                    ft.create_syntax(self.allocator, tui.query_cache()) catch null
                else
                    null;
            };

            if (buffer_meta == null and !new_buf.is_ephemeral())
                project_manager.request_vcs_id(file_path) catch {};
            break :syntax syn;
        };
        self.syntax_no_render = tp.env.get().is("no-syntax");
        self.syntax_report_timing = tp.env.get().is("syntax-report-timing");

        const ftn = if (self.file_type) |ft| ft.name else file_type_config.default.name;
        const fti = if (self.file_type) |ft| ft.icon orelse file_type_config.default.icon else file_type_config.default.icon;
        const ftc = if (self.file_type) |ft| ft.color orelse file_type_config.default.color else file_type_config.default.color;
        if (self.buffer) |buffer| {
            buffer.file_type_name = ftn;
            buffer.file_type_icon = fti;
            buffer.file_type_color = ftc;
            buffer_lsp.open(buffer);
        }

        if (buffer_meta) |meta| {
            const frame_ = tracy.initZone(@src(), .{ .name = "extract_state" });
            defer frame_.deinit();
            var iter = meta;
            try self.extract_state(&iter, .none, now);
        }

        self.eol_mode = new_buf.file_eol_mode;
        if (self.buffer_manager.get_shown_path(new_buf)) |abs_path| if (tui.get_editorconfig_values(abs_path)) |map|
            self.apply_editorconfig_values(map) catch |e| self.logger.print_err("editorconfig", "{t}", .{e});
        if (!tui.config().enable_editorconfig and self.has_editorconfig_values())
            self.clear_editorconfig_values();
        if (self.indent_is_detected())
            self.detect_indent_mode(content);

        const auto_save = if (self.buffer) |b|
            self.maybe_enable_buffer_auto_save(b)
        else
            false;

        try self.send_editor_open(file_path, new_buf.file_exists, ftn, fti, ftc, auto_save);
        project_manager.resend_diagnostics(file_path) catch {};
    }

    pub fn apply_editorconfig_values(self: *Self, map: cbor.Raw) !void {
        const values = values_from_editorconfig(try read_values(map));
        inline for (@typeInfo(ValueSources).@"struct".field_names) |name| {
            const source = @field(self.value_sources, name);
            if (source != .user) {
                if (@field(values, name)) |value|
                    self.set_value(name, value, .editorconfig)
                else if (source == .editorconfig)
                    self.set_value(name, self.config_value(name), .config);
            }
        }
        if (self.indent_is_detected()) if (self.buffer) |b|
            self.detect_indent_mode(b.store_to_string_cached(b.root, b.file_eol_mode));
        self.refresh_tab_width();
        self.update_event() catch {};
        self.need_render();
    }

    fn read_values(map: cbor.Raw) cbor.Error!EditorConfigValues {
        const info = @typeInfo(EditorConfigValues);
        var v: EditorConfigValues = .{};
        var iter = map.bytes;
        var len = try cbor.decodeMapHeader(&iter);
        while (len > 0) : (len -= 1) {
            var key: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &key)) return error.InvalidMapType;
            var value: cbor.Raw = undefined;
            if (!try cbor.matchValue(&iter, cbor.extract(&value))) return error.InvalidMapType;
            inline for (info.@"struct".field_names, info.@"struct".field_types) |name, T| if (std.mem.eql(u8, key, name)) {
                var typed: @typeInfo(T).optional.child = undefined;
                if (cbor.matchValue(&value.bytes, cbor.extract(&typed)) catch false)
                    @field(v, name) = typed;
            };
        }
        return v;
    }

    fn values_from_editorconfig(v: EditorConfigValues) Values {
        return .{
            .indent_mode = if (v.indent_style) |style| switch (style) {
                .space => .spaces,
                .tab => .tabs,
            } else if (v.indent_size != null and tui.config().indent_mode == .auto)
                .spaces
            else
                null,
            .indent_size = v.indent_size,
            .tab_width = v.tab_width,
            .trim_trailing_whitespace_on_save = v.trim_trailing_whitespace,
            .final_newline_on_save = if (v.insert_final_newline) |insert_final_newline|
                if (insert_final_newline) .insert else .remove
            else
                null,
            .eol_mode = if (v.end_of_line) |eol| switch (eol) {
                .lf => .lf,
                .crlf => .crlf,
                .cr => null,
            } else null,
        };
    }

    fn config_value(self: *const Self, comptime name: []const u8) ValueType(name) {
        if (comptime std.mem.eql(u8, name, "tab_width")) return tui.get_tab_width();
        if (comptime std.mem.eql(u8, name, "eol_mode")) return if (self.buffer) |b| b.last_save_eol_mode else .lf;
        return @field(tui.config(), name);
    }

    fn set_value(self: *Self, comptime name: []const u8, new: ValueType(name), source: ValueSource) void {
        const value = &@field(self, name);
        const old_source = @field(self.value_sources, name);
        if (value.* != new or old_source != source)
            std.log.scoped(.editorconfig).debug("{s}: {any} ({t}) -> {any} ({t})", .{ name, value.*, old_source, new, source });
        value.* = new;
        @field(self.value_sources, name) = source;
        if (comptime std.mem.eql(u8, name, "eol_mode")) if (source != .editorconfig) if (self.buffer) |b| {
            b.file_eol_mode = new;
        };
    }

    fn has_editorconfig_values(self: *const Self) bool {
        inline for (@typeInfo(ValueSources).@"struct".field_names) |name|
            if (@field(self.value_sources, name) == .editorconfig) return true;
        return false;
    }

    pub fn clear_editorconfig_values(self: *Self) void {
        self.apply_editorconfig_values(empty_cbor_map) catch {};
    }

    const empty_cbor_map: cbor.Raw = .{ .bytes = &[_]u8{0xa0} };

    fn maybe_enable_buffer_auto_save(self: *Self, buffer: *Buffer) bool {
        if (self.restored_state) return false;
        if (!tui.config().enable_auto_save) return false;
        const self_file_type = self.file_type orelse return false;

        enable: {
            const file_types = tui.config().limit_auto_save_file_types orelse break :enable;
            for (file_types) |file_type|
                if (std.mem.eql(u8, file_type, self_file_type.name))
                    break :enable;
            return false;
        }
        buffer.enable_auto_save();
        return !buffer.is_ephemeral();
    }

    fn indent_is_detected(self: *const Self) bool {
        return tui.config().indent_mode == .auto and
            self.value_sources.indent_mode == .config and
            self.value_sources.indent_size == .config;
    }

    fn buffer_reloaded(self: *Self) void {
        if (!self.indent_is_detected()) return;
        const b = self.buffer orelse return;
        self.detect_indent_mode(b.store_to_string_cached(b.root, b.file_eol_mode));
        self.need_render();
    }

    fn detect_indent_mode(self: *Self, content: []const u8) void {
        if (self.buffer) |buf| {
            if (buf.detected_indent_size) |detected_indent_size| {
                self.indent_size = detected_indent_size;
                self.indent_mode = .spaces;
                return;
            }
        }
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == '\t') {
                self.indent_size = self.tab_width;
                self.indent_mode = .tabs;
                return;
            }
        }
        self.indent_size = tui.config().indent_size;
        self.indent_mode = .spaces;
    }

    fn refresh_tab_width(self: *Self) void {
        self.metrics = self.plane.metrics(self.tab_width);
        switch (self.indent_mode) {
            .spaces, .auto => {},
            .tabs => self.indent_size = self.tab_width,
        }
    }

    pub fn set_editor_tab_width(self: *Self, ctx: Context) Result {
        var tab_width: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&tab_width)}))
            return error.InvalidSetTabWidthArgument;
        self.set_value("tab_width", tab_width, .user);
        self.refresh_tab_width();
    }
    pub const set_editor_tab_width_meta: Meta = .{ .arguments = &.{.integer} };

    fn retire_buffer(self: *Self, buffer: *Buffer, meta: ?[]const u8) void {
        self.buffer_manager.remove_listener(buffer, self.buffer_listener());
        self.buffer_manager.retire(buffer, meta);
        auto_save_buffer(buffer, .on_focus_change);
    }

    fn buffer_listener(self: *Self) Buffer.Manager.Listener {
        return .{ .id = @intFromPtr(self), .track = .full, .target = .{ .event_handler = EventHandler.bind(self, receive_buffer_event) } };
    }

    fn receive_buffer_event(self: *Self, _: tp.pid_ref, m: tp.message) tp.result {
        const buffer = self.buffer orelse return;
        var buffer_id: Buffer.Id = undefined;
        var path: []const u8 = undefined;
        if (try m.match(.{ "buffer", "deleted", tp.extract(&buffer_id), tp.more })) {
            if (buffer_id == buffer.id) self.buffer_deleted(buffer);
        } else if (try m.match(.{ "buffer", "renamed", tp.extract(&buffer_id), tp.extract(&path), tp.more })) {
            if (buffer_id == buffer.id) self.buffer_renamed(path) catch |e| return tp.exit_error(e, @errorReturnTrace());
        } else if (try m.match(.{ "buffer", "reloaded", tp.extract(&buffer_id), tp.more })) {
            if (buffer_id == buffer.id) self.buffer_reloaded();
        }
    }

    fn buffer_deleted(self: *Self, buffer: *Buffer) void {
        self.buffer_manager.remove_listener(buffer, self.buffer_listener());
        self.cancel_all_selections();
        self.buffer = null;
        self.syntax_job = null;
        self.plane.erase();
        self.plane.home();
        _ = self.handlers.msg(.{ "E", "close" }) catch {};
    }

    fn close(self: *Self) !void {
        var meta: std.Io.Writer.Allocating = .init(self.allocator);
        defer meta.deinit();
        self.write_state(&meta.writer) catch {};
        if (self.buffer) |b_mut| self.retire_buffer(b_mut, meta.written());
        self.cancel_all_selections();
        self.buffer = null;
        self.syntax_job = null;
        self.plane.erase();
        self.plane.home();
        _ = try self.handlers.msg(.{ "E", "close" });
    }

    fn save(self: *Self, then: ?cbor.Raw) !void {
        return self.save_overwrite(then, .check);
    }

    fn save_overwrite(self: *Self, then: ?cbor.Raw, overwrite: Buffer.Manager.Overwrite) !void {
        const b = self.buffer orelse return error.Stop;
        if (b.is_ephemeral() or !b.is_dirty()) {
            if (b.is_ephemeral())
                self.logger.print_err("save", "ephemeral buffer, use save as", .{})
            else
                self.logger.print("no changes to save", .{});
            if (then) |msg| try tp.self_pid().send_raw(.{ .buf = msg.bytes });
            return;
        }
        if (self.file_path == null) return error.SaveNoFileName;
        try self.apply_save_transform(b);
        self.buffer_manager.save(b, .{ .auto_save = b.is_auto_save(), .overwrite = overwrite, .then = then }) catch |e| switch (e) {
            error.FileChangedOnDisk => self.logger.print_err("save", "{s} changed on disk, use force_save_file to overwrite", .{b.get_file_path()}),
            else => return e,
        };
    }

    pub fn apply_save_transform(self: *Self, b: *Buffer) !void {
        if (self.value_sources.eol_mode != .config) b.file_eol_mode = self.eol_mode;
        var root = b.root;
        var changed = false;
        if (self.trim_trailing_whitespace_on_save) {
            const lines = root.lines();
            var row: usize = 0;
            while (row < lines) : (row += 1) {
                if (self.has_cursor_on_row(row)) continue;
                const last = find_last_non_ws(root, row, self.metrics);
                const w = root.line_width(row, self.metrics) catch break;
                if (last < w) {
                    root = self.collapse_trailing_ws_line(root, row, b.allocator);
                    changed = true;
                }
            }
        }
        const new_root = switch (self.final_newline_on_save) {
            .keep => null,
            .insert => try root.add_final_newline(b.allocator, self.metrics),
            .remove => self.remove_final_newline(root, b.allocator),
        };
        if (new_root) |root_| {
            root = root_;
            changed = true;
        }
        if (!changed) return;
        try self.update_buf(root, root_mod.get_now());
        self.need_render();
        self.clamp(root_mod.get_now());
    }

    fn remove_final_newline(self: *Self, root: Buffer.Root, allocator: Allocator) ?Buffer.Root {
        const lines = root.lines();
        if (lines < 2 or self.has_cursor_on_row(lines - 1)) return null;
        if ((root.line_width(lines - 1, self.metrics) catch return null) != 0) return null;
        const end: Cursor = .{ .row = lines - 1, .col = 0 };
        const begin: Cursor = .{ .row = lines - 2, .col = root.line_width(lines - 2, self.metrics) catch return null };
        var cursel: CurSel = .{ .cursor = end, .selection = .{ .begin = begin, .end = end } };
        return self.delete_selection(root, &cursel, allocator) catch null;
    }

    fn has_cursor_on_row(self: *const Self, row: usize) bool {
        for (self.cursels.items) |cursel_| if (cursel_) |cursel| {
            if (cursel.cursor.row == row) return true;
        };
        return false;
    }

    pub fn buffer_saved(self: *Self, file_path: []const u8, auto_save: bool) void {
        self.send_editor_save(file_path, auto_save) catch {};
        self.last.dirty = false;
        self.update_event() catch {};
    }

    fn then_message(self: *Self, then_cmd: []const u8, then_args: cbor.Raw) !cbor.Raw {
        var msg: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer msg.deinit();
        try cbor.writeArrayHeader(&msg.writer, 3);
        try cbor.writeValue(&msg.writer, "cmd");
        try cbor.writeValue(&msg.writer, then_cmd);
        try msg.writer.writeAll(then_args.bytes);
        return .{ .bytes = try msg.toOwnedSlice() };
    }

    pub fn push_cursor(self: *Self) !void {
        const primary = self.cursels.getLastOrNull() orelse CurSel{} orelse CurSel{};
        (try self.cursels.addOne(self.allocator)).* = primary;
    }

    pub fn pop_cursor(self: *Self, ctx: Context) Result {
        if (self.cursels.items.len > 1) {
            const cursel = self.cursels.pop() orelse return orelse return;
            if (cursel.selection) |sel| if (self.find_selection_match(sel)) |match| {
                match.has_selection = false;
            };
        }
        self.clamp(ctx.now);
    }
    pub const pop_cursor_meta: Meta = .{ .description = "Remove last added cursor" };

    pub fn get_primary(self: *const Self) *CurSel {
        var idx = self.cursels.items.len;
        while (idx > 0) : (idx -= 1)
            if (self.cursels.items[idx - 1]) |*primary|
                return primary;
        if (idx == 0) {
            self.logger.print("ERROR: no more cursors", .{});
            (@constCast(self).cursels.addOne(self.allocator) catch |e| switch (e) {
                error.OutOfMemory => @panic("get_primary error.OutOfMemory"),
            }).* = CurSel{};
        }
        return self.get_primary();
    }

    pub fn get_cursor_abs(self: *const Self, cursor: Cursor) ?Cursor {
        const pos = self.screen_cursor(&cursor) orelse return null;
        const y, const x = self.plane.rel_yx_to_abs(@intCast(pos.row), @intCast(pos.col));
        return .{ .row = @intCast(y), .col = @intCast(x) };
    }

    pub fn get_primary_abs(self: *const Self) ?Cursor {
        return self.get_cursor_abs(self.get_primary().cursor);
    }

    pub fn get_cursor_scr(self: *const Self, cursor: Cursor) ?Cursor {
        return self.screen_cursor(&cursor);
    }

    pub fn get_primary_scr(self: *const Self) ?Cursor {
        return self.get_cursor_scr(self.get_primary().cursor);
    }

    fn store_undo_meta(self: *Self, allocator: Allocator) ![]u8 {
        var meta: std.Io.Writer.Allocating = .init(allocator);
        defer meta.deinit();

        try cbor.writeArrayHeader(&meta.writer, 2);

        try cbor.writeArrayHeader(&meta.writer, self.count_cursels_saved());
        for (self.cursels_saved.items) |*cursel_| if (cursel_.*) |*cursel|
            try cursel.write(&meta.writer);

        try cbor.writeArrayHeader(&meta.writer, self.count_cursels());
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            try cursel.write(&meta.writer);

        return meta.toOwnedSlice();
    }

    pub fn update_buf(self: *Self, root: Buffer.Root, now: std.Io.Timestamp) !void {
        const b = self.buffer orelse return error.Stop;
        return self.update_buf_and_eol_mode(root, b.file_eol_mode, b.file_utf8_sanitized, now);
    }

    fn update_buf_and_eol_mode(self: *Self, root: Buffer.Root, eol_mode: Buffer.EolMode, utf8_sanitized: bool, now: std.Io.Timestamp) !void {
        const b = self.buffer orelse return error.Stop;
        self.collapse_duplicate_cursors();
        var sfa_buf: [512]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        if (!self.pause_undo) {
            const meta = try self.store_undo_meta(sfa_allocator);
            defer sfa_allocator.free(meta);
            try b.store_undo(meta);
        }
        b.update(root, now);
        b.file_eol_mode = eol_mode;
        b.file_utf8_sanitized = utf8_sanitized;
        try self.send_editor_modified();
    }

    fn restore_cursels_array(self: *Self, iter: *[]const u8) !void {
        var len = cbor.decodeArrayHeader(iter) catch return error.UndoMetaSyntaxCurSelsError;
        while (len > 0) : (len -= 1) {
            var cursel: CurSel = .{};
            if (!try cursel.extract(iter)) return error.UndoMetaSyntaxCurSelError;
            (try self.cursels.addOne(self.allocator)).* = cursel;
        }
    }

    fn restore_undo_meta(self: *Self, meta: []const u8) !void {
        if (meta.len == 0) return;
        self.clear_all_cursors();
        var iter = meta;
        if ((cbor.decodeArrayHeader(&iter) catch return error.UndoMetaSyntaxError) != 2) return error.UndoMetaSyntaxError;
        return self.restore_cursels_array(&iter);
    }

    fn restore_redo_meta(self: *Self, meta: []const u8) !void {
        if (meta.len == 0) return;
        self.clear_all_cursors();
        var iter = meta;
        if ((cbor.decodeArrayHeader(&iter) catch return error.UndoMetaSyntaxError) != 2) return error.UndoMetaSyntaxError;
        try cbor.skipValue(&iter); // first array is pre-operation cursels
        return self.restore_cursels_array(&iter); // second array is post-operation cursels
    }

    fn restore_undo(self: *Self, ctx: Context) !void {
        if (self.pause_undo)
            try self.resume_undo_history(ctx);
        if (self.buffer) |b_mut| {
            try self.send_editor_jump_source();
            self.cancel_all_matches();
            const meta = b_mut.undo(ctx.now) catch |e| switch (e) {
                error.Stop => {
                    self.logger.print("nothing to undo", .{});
                    return;
                },
            };
            try self.restore_undo_meta(meta);
            try self.send_editor_jump_destination();
        }
    }

    fn restore_redo(self: *Self, now: std.Io.Timestamp) !void {
        if (self.buffer) |b_mut| {
            try self.send_editor_jump_source();
            self.cancel_all_matches();
            const meta = b_mut.redo(now) catch |e| switch (e) {
                error.Stop => {
                    self.logger.print("nothing to redo", .{});
                    return;
                },
            };
            try self.restore_redo_meta(meta);
            try self.send_editor_jump_destination();
        }
    }

    pub fn pause_undo_history(self: *Self, _: Context) Result {
        self.pause_undo = true;
        self.pause_undo_root = self.buf_root() catch return;
        self.cursels_saved.clearAndFree(self.allocator);
        self.cursels_saved = try self.cursels.clone(self.allocator);
    }
    pub const pause_undo_history_meta: Meta = .{ .description = "Pause undo history" };

    pub fn resume_undo_history(self: *Self, ctx: Context) Result {
        self.pause_undo = false;
        const b = self.buffer orelse return;
        const root = self.buf_root() catch return;
        const paused_root = self.pause_undo_root orelse return;
        if (root == paused_root) return;
        var sfa_buf: [512]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const meta = try self.store_undo_meta(sfa_allocator);
        defer sfa_allocator.free(meta);
        b.update(paused_root, ctx.now);
        try b.store_undo(meta);
        b.update(root, ctx.now);
    }
    pub const resume_undo_history_meta: Meta = .{ .description = "Resume undo history" };

    fn collapse_trailing_ws_line(self: *Self, root: Buffer.Root, row: usize, allocator: Allocator) Buffer.Root {
        const last = find_last_non_ws(root, row, self.metrics);
        var cursel: CurSel = .{ .cursor = .{ .row = row, .col = last } };
        with_selection_const(root, move_cursor_end, &cursel, self.metrics) catch return root;
        return self.delete_selection(root, &cursel, allocator) catch root;
    }

    fn find_last_non_ws(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) usize {
        const Ctx = struct {
            col: usize = 0,
            last_non_ws: usize = 0,
            fn walker(ctx_: *anyopaque, egc: []const u8, wcwidth: usize, _: Buffer.Metrics) Buffer.Walker {
                const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
                ctx.col += wcwidth;
                switch (egc[0]) {
                    ' ', '\t' => {},
                    '\n' => return Buffer.Walker.stop,
                    else => ctx.last_non_ws = ctx.col,
                }
                return Buffer.Walker.keep_walking;
            }
        };
        var ctx: Ctx = .{};
        root.walk_egc_forward(row, Ctx.walker, &ctx, metrics) catch return 0;
        return ctx.last_non_ws;
    }

    fn find_first_non_ws(root: Buffer.Root, row: usize, metrics: Buffer.Metrics) usize {
        const Ctx = struct {
            col: usize = 0,
            fn walker(ctx_: *anyopaque, egc: []const u8, wcwidth: usize, _: Buffer.Metrics) Buffer.Walker {
                const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
                if (egc[0] == ' ' or egc[0] == '\t') {
                    ctx.col += wcwidth;
                    return Buffer.Walker.keep_walking;
                }
                return Buffer.Walker.stop;
            }
        };
        var ctx: Ctx = .{};
        root.walk_egc_forward(row, Ctx.walker, &ctx, metrics) catch return 0;
        return ctx.col;
    }

    pub fn update(self: *Self) void {
        self.update_scroll();
        self.update_event() catch {};
        if (self.diagnostic_hover_pending) |pos| if (!self.scroll_anim.animating()) {
            self.diagnostic_hover_pending = null;
            tp.self_pid().send(.{ "cmd", "show_diagnostic_hover", .{ pos.row, pos.col } }) catch {};
        };
        if (self.info_box_layer) |layer| layer.widget().update();
    }

    pub fn render(self: *Self, theme: *const Widget.Theme, focused: bool, now: std.Io.Timestamp) bool {
        const frame = tracy.initZone(@src(), .{ .name = "editor render" });
        defer frame.deinit();
        const widget_plane = self.plane;
        defer self.plane = widget_plane;
        if (self.scroll_layer) |*sl| {
            sl.prepare(&widget_plane, widget_plane.dim_y() + @intFromBool(self.scroll_offset() > 0), widget_plane.dim_x() + @intFromBool(self.hscroll_anim.pos.offset > 0));
            self.plane = sl.plane;
        }
        self.update_syntax(now) catch |e| switch (e) {
            error.Stop => {},
            else => self.logger.err("update_syntax", e),
        };
        if (self.style_cache) |*cache| {
            if (self.style_cache_theme.ptr != theme.name.ptr) {
                cache.deinit();
                self.style_cache = StyleCache.init(self.allocator);
            }
        } else {
            self.style_cache = StyleCache.init(self.allocator);
        }
        self.style_cache_theme = theme.name;
        const cache: *StyleCache = &self.style_cache.?;
        self.update_file_link_highlight();
        self.render_screen(theme, cache, focused, now);
        const info_box_visible = if (self.info_box_state) |state| state.visible else false;
        const info_box_more = if (self.info_box_layer) |layer| if (info_box_visible) layer.widget().render(theme) else false else false;
        return self.scroll_anim.animating() or self.hscroll_anim.animating() or self.syntax_refresh_full or info_box_more;
    }

    const CellType = enum {
        empty,
        character,
        space,
        tab,
        eol,
        extension,
    };
    const CellMapEntry = struct {
        cell_type: CellType = .empty,
        cursor: bool = false,
    };
    const CellMap = ViewMap(CellMapEntry, .{});

    fn render_screen(self: *Self, theme: *const Widget.Theme, cache: *StyleCache, focused: bool, now: std.Io.Timestamp) void {
        const ctx = struct {
            self: *Self,
            buf_row: usize,
            buf_col: usize = 0,
            y: usize = 0,
            x: usize = 0,
            match_idx: usize = 0,
            word_change_idx: usize = 0,
            vcs_change_idx: usize = 0,
            vcs_changes: []const Diff,
            theme: *const Widget.Theme,
            hl_row: ?usize,
            leading: bool = true,
            cell_map: CellMap,

            fn walker(ctx_: *anyopaque, leaf: *const Buffer.Leaf, _: Buffer.Metrics) Buffer.Walker {
                const ctx = @as(*@This(), @ptrCast(@alignCast(ctx_)));
                const self_ = ctx.self;
                const view = self_.view;
                const n = &self_.plane;

                if (ctx.buf_row > view.row + self_.draw_rows())
                    return Buffer.Walker.stop;

                const bufsize = 4095;
                var bufstatic: [bufsize:0]u8 = undefined;
                const len = leaf.buf.len;
                var chunk_alloc: ?[:0]u8 = null;
                var chunk: [:0]u8 = if (len > bufsize) ret: {
                    const ptr = self_.allocator.allocSentinel(u8, len, 0) catch |e| return Buffer.Walker{ .err = e };
                    chunk_alloc = ptr;
                    break :ret ptr;
                } else &bufstatic;
                defer if (chunk_alloc) |p| self_.allocator.free(p);

                @memcpy(chunk[0..leaf.buf.len], leaf.buf);
                chunk[leaf.buf.len] = 0;
                chunk.len = leaf.buf.len;

                while (chunk.len > 0) {
                    if (ctx.buf_col >= view.col + self_.draw_cols())
                        break;
                    var cell = n.cell_init();
                    const c = &cell;
                    switch (chunk[0]) {
                        0...8, 10...31, 32, 9 => {},
                        else => ctx.leading = false,
                    }
                    const bytes, const colcount = switch (chunk[0]) {
                        0...8, 10...31 => |code| ctx.self.render_control_code(c, n, code, ctx.theme),
                        32 => ctx.self.render_space(c, n),
                        9 => ctx.self.render_tab(c, n, ctx.buf_col),
                        else => render_egc(c, n, chunk),
                    };
                    if (colcount == 0) {
                        chunk = chunk[bytes..];
                        continue;
                    }
                    var cell_map_val: CellType = switch (chunk[0]) {
                        32 => .space,
                        9 => .tab,
                        else => .character,
                    };
                    const vcs_changed = is_vcs_changed_row(ctx.vcs_changes, &ctx.vcs_change_idx, ctx.buf_row);
                    self_.render_focused_line_cell(ctx.buf_row, c);
                    if (ctx.hl_row) |hl_row| if (hl_row == ctx.buf_row)
                        self_.render_line_highlight_cell(ctx.theme, c);
                    if (vcs_changed) self_.render_vcs_changed_line_cell(ctx.theme, c);
                    self_.render_word_changes(&ctx.word_change_idx, ctx.theme, c);
                    self_.render_matches(&ctx.match_idx, ctx.theme, c);
                    self_.render_selections(ctx.theme, c);

                    var advance = colcount;
                    if (ctx.buf_col < view.col) {
                        advance = if (ctx.buf_col + advance >= view.col)
                            ctx.buf_col + advance - view.col
                        else
                            0;
                    }
                    if (ctx.buf_col >= view.col) {
                        _ = n.putc(c) catch {};
                        ctx.cell_map.set_yx(ctx.y, ctx.x, .{ .cell_type = cell_map_val });
                        if (cell_map_val == .tab) cell_map_val = .extension;
                        advance -= 1;
                        ctx.x += 1;
                        n.cursor_move_yx(@intCast(ctx.y), @intCast(ctx.x));
                    }
                    while (advance > 0) : (advance -= 1) {
                        if (ctx.x >= self_.draw_cols()) break;
                        var cell_ = n.cell_init();
                        const c_ = &cell_;
                        self_.render_focused_line_cell(ctx.buf_row, c_);
                        if (ctx.hl_row) |hl_row| if (hl_row == ctx.buf_row)
                            self_.render_line_highlight_cell(ctx.theme, c_);
                        if (vcs_changed) self_.render_vcs_changed_line_cell(ctx.theme, c_);
                        self_.render_word_changes(&ctx.word_change_idx, ctx.theme, c_);
                        self_.render_matches(&ctx.match_idx, ctx.theme, c_);
                        self_.render_selections(ctx.theme, c_);
                        _ = n.putc(c_) catch {};
                        ctx.cell_map.set_yx(ctx.y, ctx.x, .{ .cell_type = cell_map_val });
                        if (cell_map_val == .tab) cell_map_val = .extension;
                        ctx.x += 1;
                        n.cursor_move_yx(@intCast(ctx.y), @intCast(ctx.x));
                    }
                    ctx.buf_col += colcount;
                    chunk = chunk[bytes..];
                }

                if (leaf.eol) {
                    if (ctx.buf_col >= view.col) {
                        const vcs_changed = is_vcs_changed_row(ctx.vcs_changes, &ctx.vcs_change_idx, ctx.buf_row);
                        var c = ctx.self.render_eol(n);
                        self_.render_focused_line_cell(ctx.buf_row, &c);
                        if (ctx.hl_row) |hl_row| if (hl_row == ctx.buf_row)
                            self_.render_line_highlight_cell(ctx.theme, &c);
                        if (vcs_changed) self_.render_vcs_changed_line_cell(ctx.theme, &c);
                        self_.render_matches(&ctx.match_idx, ctx.theme, &c);
                        self_.render_selections(ctx.theme, &c);
                        _ = n.putc(&c) catch {};
                        var term_cell = render_terminator(n, ctx.theme);
                        self_.render_focused_line_cell(ctx.buf_row, &term_cell);
                        if (ctx.hl_row) |hl_row| if (hl_row == ctx.buf_row)
                            self_.render_line_highlight_cell(ctx.theme, &term_cell);
                        if (vcs_changed) self_.render_vcs_changed_line_cell(ctx.theme, &term_cell);
                        _ = n.putc(&term_cell) catch {};
                        ctx.cell_map.set_yx(ctx.y, ctx.x, .{ .cell_type = .eol });
                    }
                    ctx.buf_row += 1;
                    ctx.buf_col = 0;
                    ctx.y += 1;
                    ctx.x = 0;
                    ctx.leading = true;
                    if (ctx.y >= self_.draw_rows()) return Buffer.Walker.stop;
                    n.cursor_move_yx(@intCast(ctx.y), @intCast(ctx.x));
                }
                return Buffer.Walker.keep_walking;
            }
        };
        const pc_row: usize = self.get_primary().cursor.row;
        const hl_row: ?usize = if (tui.config().highlight_current_line) blk: {
            if (self.get_primary().selection) |_|
                if (theme.editor_selection.bg) |sel_bg|
                    if (theme.editor_line_highlight.bg) |hl_bg|
                        if (sel_bg.color == hl_bg.color and sel_bg.alpha == hl_bg.alpha)
                            break :blk null;
            break :blk pc_row;
        } else null;
        var ctx_: ctx = .{
            .self = self,
            .buf_row = self.view.row,
            .theme = theme,
            .hl_row = hl_row,
            .cell_map = CellMap.init(self.allocator, self.draw_rows(), self.draw_cols()) catch @panic("OOM"),
            .vcs_changes = self.vcs_changes(),
        };
        defer ctx_.cell_map.deinit(self.allocator);
        const root = self.buf_root() catch return;

        {
            const frame = tracy.initZone(@src(), .{ .name = "editor render screen" });
            defer frame.deinit();

            self.plane.set_base_style(theme.editor);
            self.plane.erase();
            self.render_focused_lines();
            if (hl_row) |row|
                self.render_line_highlight(row, theme) catch {};
            self.render_vcs_changed_lines(theme);
            self.plane.home();
            _ = root.walk_from_line_begin_const(self.view.row, ctx.walker, &ctx_, self.metrics) catch {};
        }
        switch (self.render_syntax(theme, cache, root) catch .plain) {
            .with_diffs => self.render_diff_words(theme, root) catch {},
            else => {},
        }
        if (self.inline_vcs_diff() != .none and tui.config().inline_vcs_diff_show_deletions)
            self.render_word_deletions(theme);
        self.render_cursors(ctx_.cell_map, focused) catch {};
        self.render_whitespace_map(theme, ctx_.cell_map) catch {};
        const pc_row_diag = if (tui.config().inline_diagnostics.show_undercurl())
            self.render_diagnostics(theme, pc_row, hl_row, ctx_.cell_map)
        else
            false;
        if (tui.config().inline_vcs_blame and !pc_row_diag)
            self.render_blame(theme, hl_row, ctx_.cell_map, now) catch {};
        self.render_column_highlights() catch {};
        self.render_jump_labels(theme);
        self.render_file_link_highlight(theme);
    }

    fn render_cursors(self: *Self, cell_map: CellMap, focused: bool) !void {
        const frame = tracy.initZone(@src(), .{ .name = "editor render cursors" });
        defer frame.deinit();
        self.plane.clear_multi_cursors(self.allocator);
        for (self.cursels.items[0 .. self.cursels.items.len - 1]) |*cursel_| if (cursel_.*) |*cursel| {
            const cursor = cursel.cursor;
            try self.render_cursor_secondary(&cursor, cell_map);
        };
        try self.render_cursor_primary(&self.get_primary().cursor, cell_map, focused);
    }

    fn render_cursor_primary(self: *Self, cursor: *const Cursor, cell_map: CellMap, focused_: bool) !void {
        const focused = focused_ or self.cursor_focus_override;
        const shape: @import("renderer").CursorShape = if (focused) tui.get_cursor_shape() else .unfocused;
        const screen_pos = self.drawn_cursor(cursor);
        if (screen_pos) |pos| set_cell_map_cursor(cell_map, pos.row, pos.col);

        if (screen_pos) |pos|
            self.render_term_cursor(pos, shape)
        else if (tui.is_mainview_focused() and self.has_secondary_cursors())
            self.hide_term_cursor(shape);
    }

    fn render_cursor_secondary(self: *Self, cursor: *const Cursor, cell_map: CellMap) !void {
        const pos = self.drawn_cursor(cursor) orelse return;
        set_cell_map_cursor(cell_map, pos.row, pos.col);
        self.render_term_cursor_secondary(pos);
    }

    inline fn render_term_cursor(self: *Self, pos: Cursor, shape: anytype) void {
        self.plane.cursor_enable(@intCast(pos.row), @intCast(pos.col), shape);
    }

    inline fn render_term_cursor_secondary(self: *Self, pos: Cursor) void {
        self.plane.show_multi_cursor_yx(self.allocator, @intCast(pos.row), @intCast(pos.col)) catch return;
    }

    inline fn hide_term_cursor(self: *Self, shape: anytype) void {
        self.plane.cursor_hide(shape);
    }

    inline fn set_cell_map_cursor(cell_map: CellMap, y: usize, x: usize) void {
        const cell_type = cell_map.get_yx(y, x).cell_type;
        cell_map.set_yx(y, x, .{ .cursor = true, .cell_type = cell_type });
    }

    fn render_jump_labels(self: *Self, theme: *const Widget.Theme) void {
        if (self.jump_labels_.len == 0) return;
        const frame = tracy.initZone(@src(), .{ .name = "editor jump labels" });
        defer frame.deinit();

        const style: Widget.Theme.Style = .{ .fg = theme.editor_match.fg, .bg = theme.editor_match.bg, .fs = .bold };
        const typed_style: Widget.Theme.Style = .{ .fg = theme.editor.fg, .bg = theme.editor_match.bg };

        for (self.jump_labels_) |label| {
            const typed: usize = if (self.jump_label_prefix) |prefix| blk: {
                if (label.text[0] != prefix) continue;
                break :blk 1;
            } else 0;
            self.render_jump_label(label, typed, style, typed_style);
        }
    }

    fn render_jump_label(self: *Self, label: jump_labels.Label, typed: usize, style: Widget.Theme.Style, typed_style: Widget.Theme.Style) void {
        const pos = self.drawn_cursor(&label.pos) orelse return;
        for (label.text, 0..) |c, i| {
            const x = pos.col + i;
            if (x >= self.draw_cols()) break;
            self.plane.cursor_move_yx(@intCast(pos.row), @intCast(x));
            var cell = self.plane.cell_init();
            cell.set_style(if (i < typed) typed_style else style);
            _ = self.plane.cell_load(&cell, &.{c}) catch continue;
            _ = self.plane.putc(&cell) catch {};
        }
    }

    fn render_column_highlights(self: *Self) !void {
        const frame = tracy.initZone(@src(), .{ .name = "column highlights" });
        defer frame.deinit();
        const hl_cols: []const u16 = tui.highlight_columns();
        const alpha: u8 = tui.config().highlight_columns_alpha;
        const offset = self.view.col;
        for (hl_cols) |hl_col| {
            if (hl_col > (self.draw_cols() + offset)) continue;
            for (0..self.draw_rows()) |row| for (0..self.draw_cols()) |col| {
                const view_col = col + offset;
                if (hl_col <= view_col) {
                    self.plane.cursor_move_yx(@intCast(row), @intCast(col));
                    var cell = self.plane.cell_init();
                    _ = self.plane.at_cursor_cell(&cell) catch return;
                    cell.dim_bg(alpha);
                    _ = self.plane.putc(&cell) catch {};
                }
            };
        }
    }

    fn render_focused_lines(self: *Self) void {
        const lines = self.focused_lines orelse return;
        const first = @max(lines.first, self.view.row);
        const last = @min(lines.last + 1, self.view.row + self.draw_rows());
        for (first..@max(first, last)) |row| for (0..self.draw_cols()) |x| {
            self.plane.cursor_move_yx(@intCast(row - self.view.row), @intCast(x));
            var cell = self.plane.cell_init();
            _ = self.plane.at_cursor_cell(&cell) catch return;
            self.render_focused_line_cell(row, &cell);
            _ = self.plane.putc(&cell) catch {};
        };
    }

    inline fn render_focused_line_cell(self: *const Self, row: usize, cell: *Cell) void {
        if (self.is_focused_line(row)) cell.dim_bg(tui.config().highlight_columns_alpha);
    }

    pub fn is_focused_line(self: *const Self, row: usize) bool {
        const lines = self.focused_lines orelse return false;
        return lines.first <= row and row <= lines.last;
    }

    fn render_line_highlight(self: *Self, pc_row: usize, theme: *const Widget.Theme) !void {
        if (!self.is_row_drawn(pc_row)) return;
        const row = pc_row - self.view.row;
        for (0..self.draw_cols()) |i| {
            self.plane.cursor_move_yx(@intCast(row), @intCast(i));
            var cell = self.plane.cell_init();
            _ = self.plane.at_cursor_cell(&cell) catch return;
            self.render_line_highlight_cell(theme, &cell);
            _ = self.plane.putc(&cell) catch {};
        }
    }

    fn render_vcs_changed_lines(self: *Self, theme: *const Widget.Theme) void {
        const changes = self.vcs_changes();
        var idx: usize = 0;
        for (self.view.row..self.view.row + self.draw_rows()) |row| {
            if (!is_vcs_changed_row(changes, &idx, row)) continue;
            for (0..self.draw_cols()) |x| {
                self.plane.cursor_move_yx(@intCast(row - self.view.row), @intCast(x));
                var cell = self.plane.cell_init();
                _ = self.plane.at_cursor_cell(&cell) catch return;
                self.render_vcs_changed_line_cell(theme, &cell);
                _ = self.plane.putc(&cell) catch {};
            }
        }
    }

    inline fn render_vcs_changed_line_cell(_: *const Self, theme: *const Widget.Theme, cell: *Cell) void {
        cell.set_style_bg(theme.diff_editor_inserted_line);
    }

    /// the vcs changes that the editor shows as changed lines
    fn vcs_changes(self: *const Self) []const Diff {
        return if (self.inline_vcs_diff() == .none) &.{} else self.changes.items;
    }

    /// files excluded from cursor position restore get no inline diff
    pub fn inline_vcs_diff(self: *const Self) @import("config").InlineVcsDiff {
        const file_path = self.file_path orelse return .none;
        if (tui.is_restore_last_cursor_position_excluded(file_path)) return .none;
        return tui.config().inline_vcs_diff;
    }

    /// `changes` are in line order and `idx` keeps the position from one row to the next
    fn is_vcs_changed_row(changes: []const Diff, idx: *usize, row: usize) bool {
        while (idx.* < changes.len) : (idx.* += 1) {
            const change = changes[idx.*];
            if (change.kind == .delete or change.line + change.lines <= row) continue;
            return change.line <= row;
        }
        return false;
    }

    /// marks the rows from `first_row` that the vcs changes show as changed lines
    pub fn get_vcs_changed_lines(self: *const Self, first_row: usize, lines: []?DiffLine) void {
        const changes = self.vcs_changes();
        var idx: usize = 0;
        for (lines, first_row..) |*line, row|
            if (is_vcs_changed_row(changes, &idx, row)) {
                line.* = .inserted;
            };
    }

    /// underlines deleted text
    fn render_word_deletions(self: *Self, theme: *const Widget.Theme) void {
        const color = (theme.diff_editor_removed_text.bg orelse return).color;
        for (self.word_deletions.items) |deletion_| {
            const deletion = deletion_ orelse continue;
            const row = deletion.match.begin.row;
            if (!self.is_row_drawn(row)) continue;
            const begin = deletion.match.begin.col;
            for (begin..begin + deletion.width) |col| {
                if (col < self.view.col) continue;
                const x = col - self.view.col;
                if (x >= self.draw_cols()) break;
                self.plane.cursor_move_yx(@intCast(row - self.view.row), @intCast(x));
                var cell = self.plane.cell_init();
                _ = self.plane.at_cursor_cell(&cell) catch return;
                cell.set_underline(color);
                _ = self.plane.putc(&cell) catch {};
            }
        }
    }

    fn render_matches(self: *const Self, last_idx: *usize, theme: *const Widget.Theme, cell: *Cell) void {
        if (self.match_at_cell(self.matches.items, last_idx)) |match|
            self.render_match_cell(theme, cell, match);
    }

    fn render_word_changes(self: *const Self, last_idx: *usize, theme: *const Widget.Theme, cell: *Cell) void {
        if (self.match_at_cell(self.word_changes.items, last_idx)) |_|
            cell.set_style_bg(theme.diff_editor_inserted_text);
    }

    /// `matches` are in buffer order and `last_idx` keeps the position from one cell to the next
    fn match_at_cell(self: *const Self, matches: []const ?Match, last_idx: *usize) ?Match {
        var y: i32 = undefined;
        var x: i32 = undefined;
        self.plane.cursor_yx(&y, &x);
        while (last_idx.* < matches.len) {
            const match = matches[last_idx.*] orelse {
                last_idx.* += 1;
                continue;
            };
            if (self.is_point_before_selection(match, y, x))
                return null;
            if (self.is_point_in_selection(match, y, x))
                return match;
            last_idx.* += 1;
        }
        return null;
    }

    fn render_selections(self: *const Self, theme: *const Widget.Theme, cell: *Cell) void {
        var y: i32 = undefined;
        var x: i32 = undefined;
        self.plane.cursor_yx(&y, &x);

        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            if (cursel.selection) |sel_| {
                var sel = sel_;
                sel.normalize();
                if (self.is_point_in_selection(sel, y, x))
                    return self.render_selection_cell(theme, cell);
            };
    }

    fn render_file_link_highlight(self: *Self, theme: *const Widget.Theme) void {
        const match = self.file_link_highlight orelse return;
        const pos = self.drawn_cursor(&match.begin) orelse return;
        self.plane.cursor_move_yx(@intCast(pos.row), @intCast(pos.col));
        var col = pos.col;
        while (col < match.end.col) : (col += 1) {
            self.plane.cursor_move_yx(@intCast(pos.row), @intCast(col));
            self.render_file_link_highlight_cell(theme.editor_cursor_secondary);
        }
    }

    inline fn render_file_link_highlight_cell(self: *Self, style: Widget.Theme.Style) void {
        var cell = self.plane.cell_init();
        _ = self.plane.at_cursor_cell(&cell) catch return;
        cell.set_style(.{ .fs = .undercurl });
        if (style.bg) |ul_col| cell.set_under_color(ul_col.color);
        _ = self.plane.putc(&cell) catch {};
    }

    fn render_diagnostics(self: *Self, theme: *const Widget.Theme, pc_row: usize, hl_row: ?usize, cell_map: CellMap) bool {
        var diagnostic_on_pc_row: bool = false;
        for (self.diagnostics.items) |*diag| {
            if (diag.sel.begin.row == pc_row and tui.config().inline_diagnostics.show_text())
                diagnostic_on_pc_row = true;
            self.render_diagnostic(diag, theme, hl_row, cell_map);
        }
        return diagnostic_on_pc_row;
    }

    fn render_diagnostic(self: *Self, diag: *const Diagnostic, theme: *const Widget.Theme, hl_row: ?usize, cell_map: CellMap) void {
        const screen_width = self.view.cols;
        const pos = self.drawn_cursor(&diag.sel.begin) orelse return;
        var style = switch (diag.get_severity()) {
            .Error => theme.editor_error,
            .Warning => theme.editor_warning,
            .Information => theme.editor_information,
            .Hint => theme.editor_hint,
        };
        if (hl_row) |hlr| if (hlr == diag.sel.begin.row) {
            style = .{ .fg = style.fg, .bg = theme.editor_line_highlight.bg };
        };

        self.plane.cursor_move_yx(@intCast(pos.row), @intCast(pos.col));
        self.render_diagnostic_cell(style);
        if (diag.sel.begin.row == diag.sel.end.row) {
            var col = pos.col;
            while (col < diag.sel.end.col) : (col += 1) {
                self.plane.cursor_move_yx(@intCast(pos.row), @intCast(col));
                self.render_diagnostic_cell(style);
            }
        }
        if (!tui.config().inline_diagnostics.show_text()) return;
        var space_begin = screen_width;
        while (space_begin > 0) : (space_begin -= 1)
            if (cell_map.get_yx(pos.row, space_begin).cell_type != .empty) break;
        if (screen_width > min_diagnostic_view_len and space_begin < screen_width - min_diagnostic_view_len)
            self.render_diagnostic_message(diag.message, pos.row, screen_width - space_begin - 1, style);
    }

    fn render_diagnostic_message(self: *Self, message_: []const u8, y: usize, max_space: usize, style: Widget.Theme.Style) void {
        self.plane.set_style(style);
        var iter = std.mem.splitScalar(u8, message_, '\n');
        if (iter.next()) |message| {
            switch (tui.config().inline_diagnostics_alignment) {
                .right => _ = self.plane.print_aligned_right(@intCast(y), " • {s}", .{message[0..@min(max_space - 4, message.len)]}) catch {},
                .left => {
                    const width = self.plane.window.width;
                    self.plane.cursor_move_yx(@intCast(y), @intCast(width -| max_space + 1));
                    _ = self.plane.print(" • {s}", .{message}) catch 0;
                },
            }
        }
    }

    inline fn render_diagnostic_cell(self: *Self, style: Widget.Theme.Style) void {
        var cell = self.plane.cell_init();
        _ = self.plane.at_cursor_cell(&cell) catch return;
        cell.set_style(.{ .fs = .undercurl });
        if (style.fg) |ul_col| cell.set_under_color(ul_col.color);
        _ = self.plane.putc(&cell) catch {};
    }

    /// Get delta line from HEAD version with diffs
    inline fn get_delta_lines_until_row(self: *const Self, row_: usize) ?usize {
        const row: isize = @intCast(row_);
        var delta_lines: isize = 0;

        for (self.changes.items) |change| {
            if (change.line > row)
                break;

            if (change.kind == .insert or change.kind == .modify)
                if (row >= change.line and row < change.line + change.lines)
                    return null;

            switch (change.kind) {
                .insert => delta_lines -= @intCast(change.lines),
                .delete => delta_lines += @intCast(change.lines),
                else => {},
            }
        }

        const head_line = delta_lines + row;
        return if (head_line < 0) null else @intCast(head_line);
    }

    pub fn get_vcs_blame(self: *const Self, row: usize) ?*const Buffer.VcsBlame.Commit {
        const buffer = self.buffer orelse return null;
        const blame_row = self.get_delta_lines_until_row(row) orelse return null;
        return buffer.get_vcs_blame(blame_row) orelse return null;
    }

    fn render_blame(self: *Self, theme: *const Widget.Theme, hl_row: ?usize, cell_map: CellMap, now: std.Io.Timestamp) !void {
        const cursor = self.get_primary().cursor;
        const pos = self.drawn_cursor(&cursor) orelse return;
        const commit = self.get_vcs_blame(cursor.row) orelse return;

        const screen_width = self.view.cols;
        var space_begin = screen_width;
        while (space_begin > 0) : (space_begin -= 1)
            if (cell_map.get_yx(pos.row, space_begin).cell_type != .empty) break;
        if (screen_width > min_diagnostic_view_len and space_begin < screen_width - min_diagnostic_view_len) {
            self.plane.set_style(.{
                .fg = theme.editor_hint.fg,
                .fs = theme.editor_hint.fs,
                .bg = if (hl_row) |_| theme.editor_line_highlight.bg else theme.editor_hint.bg,
            });

            var age_buf: [32]u8 = undefined;
            var age_stream: std.Io.Writer = .fixed(&age_buf);
            switch (tui.config().inline_vcs_blame_age) {
                .short => age_stream.print(" ({f})", .{@import("time_fmt").age_short(commit.@"author-time", now)}) catch {},
                .long => age_stream.print(", {f}", .{@import("time_fmt").age_long(commit.@"author-time", now)}) catch {},
            }
            const age = age_stream.buffered();

            const static_text = "      , ";
            const summary_freespace = screen_width -| (space_begin + static_text.len + commit.author.len + age.len);

            var buf: std.Io.Writer.Allocating = .init(self.allocator);
            defer buf.deinit();

            if (summary_freespace >= commit.summary.len) {
                _ = buf.writer.print("      {s}, {s}{s}", .{ commit.summary, commit.author, age }) catch 0;
            } else if (summary_freespace <= 3) {
                _ = buf.writer.print("      {s}{s}", .{ commit.author, age }) catch 0;
            } else {
                _ = buf.writer.print("      {s}..., {s}{s}", .{ commit.summary[0..summary_freespace -| 3], commit.author, age }) catch 0;
            }

            const msg = buf.written();

            switch (tui.config().inline_vcs_blame_alignment) {
                .left => {
                    const width = self.plane.window.width;
                    self.plane.cursor_move_yx(@intCast(pos.row), @intCast(width -| (screen_width - space_begin) + 2));
                    _ = self.plane.print("{s}", .{msg}) catch 0;
                },
                .right => _ = self.plane.print_aligned_right(@intCast(pos.row), "{s}", .{msg[0..@min(screen_width - space_begin, msg.len)]}) catch {},
            }
        }
    }

    inline fn render_selection_cell(_: *const Self, theme: *const Widget.Theme, cell: *Cell) void {
        cell.set_style_bg_opaque(theme.editor);
        cell.set_style_bg(theme.editor_selection);
    }

    inline fn render_match_cell(_: *const Self, theme: *const Widget.Theme, cell: *Cell, match: Match) void {
        cell.set_style_bg(if (match.style) |style| style else theme.editor_match);
    }

    inline fn render_line_highlight_cell(_: *const Self, theme: *const Widget.Theme, cell: *Cell) void {
        cell.set_style_bg(theme.editor_line_highlight);
    }

    inline fn render_control_code(self: *const Self, c: *Cell, n: *Plane, code: u8, theme: *const Widget.Theme) struct { usize, usize } {
        const val = Buffer.unicode.control_code_to_unicode(code);
        if (self.render_whitespace == .visible)
            c.set_style(theme.editor_whitespace);
        _ = n.cell_load(c, val) catch {};
        return .{ 1, 1 };
    }

    inline fn render_eol(_: *const Self, n: *Plane) Cell {
        const char = whitespace.char;
        var cell = n.cell_init();
        const c = &cell;
        _ = n.cell_load(c, char.blank) catch {};
        return cell;
    }

    inline fn render_terminator(n: *Plane, theme: *const Widget.Theme) Cell {
        var cell = n.cell_init();
        cell.set_style(theme.editor);
        _ = n.cell_load(&cell, "\u{2003}") catch unreachable;
        return cell;
    }

    inline fn render_space(self: *const Self, c: *Cell, n: *Plane) struct { usize, usize } {
        const char = whitespace.char;
        _ = n.cell_load(c, switch (self.render_whitespace) {
            .visible => char.visible,
            else => char.blank,
        }) catch {};
        return .{ 1, 1 };
    }

    inline fn render_tab(self: *const Self, c: *Cell, n: *Plane, abs_col: usize) struct { usize, usize } {
        const char = whitespace.char;
        const colcount = self.tab_width - (abs_col % self.tab_width);
        _ = n.cell_load(c, char.blank) catch {};
        return .{ 1, colcount };
    }

    inline fn render_egc(c: *Cell, n: *Plane, egc: [:0]const u8) struct { usize, usize } {
        const bytes = n.cell_load(c, egc) catch return .{ 1, 1 };
        const colcount = c.columns();
        return .{ bytes, colcount };
    }

    const RenderStyle = enum { plain, with_diffs };

    fn render_syntax(self: *Self, theme: *const Widget.Theme, cache: *StyleCache, root: Buffer.Root) !RenderStyle {
        const frame = tracy.initZone(@src(), .{ .name = "editor render syntax" });
        defer frame.deinit();
        const syn = self.syntax orelse return .plain;
        const Ctx = struct {
            self: *Self,
            theme: *const Widget.Theme,
            cache: *StyleCache,
            root: Buffer.Root,
            pos_cache: PosToWidthCache,
            rank: []i64,
            diff_lines: bool = false,
            fn cb(ctx: *@This(), range: syntax.Range, scope: []const u8, _: u32, idx: usize, priority: i32, pattern_index: u32, _: *const syntax.Node) error{Stop}!void {
                var sel = ctx.pos_cache.from_pos(range, ctx.root, ctx.self.metrics);

                if (idx > 0) return;

                ctx.clamp_to_view(&sel.begin);
                ctx.clamp_to_view(&sel.end);

                if (diff_line_kind(range, scope)) |kind| {
                    ctx.diff_lines = true;
                    try ctx.render_line_bg(sel, switch (kind) {
                        .inserted => ctx.theme.diff_editor_inserted_line,
                        .removed => ctx.theme.diff_editor_removed_line,
                    });
                }

                const style_ = style_cache_lookup(ctx.theme, ctx.cache, scope);
                const style = if (style_) |sty| sty.style else return;

                // nvim style ranking
                const rank: i64 = (@as(i64, priority) << 32) | @as(i64, pattern_index);

                for (sel.begin.row..sel.end.row + 1) |row| {
                    const begin_col = if (row == sel.begin.row) sel.begin.col else ctx.self.view.col;
                    const end_col = if (row == sel.end.row) sel.end.col else ctx.self.view.col + ctx.self.draw_cols();
                    const y = row - ctx.self.view.row;
                    const x = begin_col - ctx.self.view.col;
                    const end_x = end_col - ctx.self.view.col;
                    if (y >= ctx.self.draw_rows()) continue;
                    for (x..end_x) |x_| {
                        if (x_ >= ctx.self.draw_cols()) break;
                        const i = y * ctx.self.draw_cols() + x_;
                        if (rank < ctx.rank[i]) continue;
                        ctx.rank[i] = rank;
                        try ctx.render_cell(y, x_, style);
                    }
                }
            }
            fn render_line_bg(ctx: *@This(), sel: Selection, style: Widget.Theme.Style) !void {
                for (sel.begin.row..sel.end.row + 1) |row| {
                    if (!ctx.self.is_row_drawn(row)) continue;
                    const y = row - ctx.self.view.row;
                    for (0..ctx.self.draw_cols()) |x| {
                        ctx.self.plane.cursor_move_yx(@intCast(y), @intCast(x));
                        var cell = ctx.self.plane.cell_init();
                        _ = ctx.self.plane.at_cursor_cell(&cell) catch return;
                        cell.set_style_bg(style);
                        _ = ctx.self.plane.putc(&cell) catch {};
                    }
                }
            }
            fn render_cell(ctx: *@This(), y: usize, x: usize, style: Widget.Theme.Style) !void {
                ctx.self.plane.cursor_move_yx(@intCast(y), @intCast(x));
                var cell = ctx.self.plane.cell_init();
                _ = ctx.self.plane.at_cursor_cell(&cell) catch return;
                cell.set_style(style);
                _ = ctx.self.plane.putc(&cell) catch {};
            }
            fn clamp_to_view(ctx: *const @This(), cursor: *Cursor) void {
                const row_off: u32 = @intCast(ctx.self.view.row);
                const col_off: u32 = @intCast(ctx.self.view.col);
                if (cursor.row < row_off) {
                    cursor.row = row_off;
                    cursor.col = col_off;
                }
                if (cursor.row >= row_off + ctx.self.draw_rows()) {
                    cursor.row = @intCast(row_off + ctx.self.draw_rows());
                    cursor.col = @intCast(col_off + ctx.self.draw_cols());
                }
                cursor.col = std.math.clamp(cursor.col, col_off, col_off + @as(u32, @intCast(ctx.self.draw_cols())));
            }
        };
        const rank = try self.allocator.alloc(i64, self.draw_rows() * self.draw_cols());
        @memset(rank, std.math.minInt(i64));
        var ctx: Ctx = .{
            .self = self,
            .theme = theme,
            .cache = cache,
            .root = root,
            .pos_cache = try PosToWidthCache.init(self.allocator),
            .rank = rank,
        };

        defer ctx.pos_cache.deinit();
        defer self.allocator.free(rank);
        const range: syntax.Range = .{
            .start_point = .{ .row = @intCast(self.view.row), .column = 0 },
            .end_point = .{ .row = @intCast(self.view.row + self.draw_rows()), .column = 0 },
            .start_byte = 0,
            .end_byte = 0,
        };
        try syn.render(&ctx, Ctx.cb, syntax_validator.Validator(*Ctx), range, tui.config().syntax_injection_depth);
        return if (ctx.diff_lines) .with_diffs else .plain;
    }

    const diff_words_scan_rows = 64;

    fn render_diff_words(self: *Self, theme: *const Widget.Theme, root: Buffer.Root) !void {
        const first_row = self.view.row -| diff_words_scan_rows;
        const end_row = @min(self.view.row + self.draw_rows() + diff_words_scan_rows, root.lines());
        if (end_row <= first_row) return;
        const lines = try self.allocator.alloc(?DiffLine, end_row - first_row);
        defer self.allocator.free(lines);
        self.get_diff_lines(first_row, lines);

        var idx: usize = 0;
        while (idx < lines.len) {
            if (lines[idx] != .removed) {
                idx += 1;
                continue;
            }
            const removed = idx;
            while (idx < lines.len and lines[idx] == .removed) idx += 1;
            const inserted = idx;
            while (idx < lines.len and lines[idx] == .inserted) idx += 1;
            // a run cut off by the scanned rows can not be paired reliably
            if (removed == 0 and first_row > 0) continue;
            if (idx == lines.len and end_row < root.lines()) continue;
            for (0..@min(inserted - removed, idx - inserted)) |i|
                try self.render_diff_word_pair(theme, root, first_row + removed + i, first_row + inserted + i);
        }
    }

    fn render_diff_word_pair(self: *Self, theme: *const Widget.Theme, root: Buffer.Root, src_row: usize, dst_row: usize) !void {
        if (!self.is_row_drawn(src_row) and !self.is_row_drawn(dst_row)) return;
        var src: std.Io.Writer.Allocating = .init(self.allocator);
        defer src.deinit();
        try root.get_line(src_row, &src.writer, self.metrics);
        var dst: std.Io.Writer.Allocating = .init(self.allocator);
        defer dst.deinit();
        try root.get_line(dst_row, &dst.writer, self.metrics);
        if (src.written().len == 0 or dst.written().len == 0) return;

        // skip the leading '-' and '+'
        const changes = try EditSet.word_changes(self.allocator, src.written()[1..], dst.written()[1..]);
        defer changes.deinit(self.allocator);
        for (changes.src) |range| self.render_text_bg(root, src_row, range.begin + 1, range.end + 1, theme.diff_editor_removed_text);
        for (changes.dst) |range| self.render_text_bg(root, dst_row, range.begin + 1, range.end + 1, theme.diff_editor_inserted_text);
    }

    fn render_text_bg(self: *Self, root: Buffer.Root, row: usize, begin: usize, end: usize, style: Widget.Theme.Style) void {
        if (!self.is_row_drawn(row)) return;
        const begin_col = root.pos_to_width(row, begin, self.metrics) catch return;
        const end_col = root.pos_to_width(row, end, self.metrics) catch return;
        const y = row - self.view.row;
        for (begin_col..end_col) |col| {
            if (col < self.view.col) continue;
            const x = col - self.view.col;
            if (x >= self.draw_cols()) break;
            self.plane.cursor_move_yx(@intCast(y), @intCast(x));
            var cell = self.plane.cell_init();
            _ = self.plane.at_cursor_cell(&cell) catch return;
            cell.set_style_bg(style);
            _ = self.plane.putc(&cell) catch {};
        }
    }

    fn render_whitespace_map(self: *Self, theme: *const Widget.Theme, cell_map: CellMap) !void {
        const col_offset = self.view.col;
        const char = whitespace.char;
        const frame = tracy.initZone(@src(), .{ .name = "editor whitespace map" });
        defer frame.deinit();
        var curr_indent: usize = 0;
        var prev_indent: usize = 0;
        for (0..cell_map.rows) |y| {
            var leading = true;
            var leading_space = false;
            var tab_error = false;
            prev_indent = curr_indent;
            curr_indent = for (0..cell_map.cols) |x| switch (cell_map.get_yx(y, x).cell_type) {
                .empty, .character, .eol => break x,
                else => {},
            } else 0;
            const is_blank = cell_map.get_yx(y, 0).cell_type == .eol;
            for (0..cell_map.cols) |x| {
                const cell_map_entry = cell_map.get_yx(y, x);
                const cell_type = cell_map_entry.cell_type;
                const next_cell_map_entry = cell_map.get_yx(y, x + 1);
                const next_cell_type = next_cell_map_entry.cell_type;
                switch (cell_type) {
                    .space => {
                        leading_space = true;
                        tab_error = false;
                    },
                    .empty, .character, .eol => {
                        leading = false;
                        leading_space = false;
                        tab_error = false;
                    },
                    .tab => {
                        if (leading_space) tab_error = true;
                    },
                    else => {},
                }
                if (cell_type == .character)
                    continue;
                self.plane.cursor_move_yx(@intCast(y), @intCast(x));
                var cell = self.plane.cell_init();
                _ = self.plane.at_cursor_cell(&cell) catch return;
                switch (self.render_whitespace) {
                    .indent => {
                        const col = x + col_offset;
                        const is_indent_col = col % self.indent_size == 0;
                        if (leading and is_indent_col)
                            cell.cell.char.grapheme = char.indent;
                        if (is_blank and col < prev_indent and is_indent_col)
                            cell.cell.char.grapheme = char.indent;
                    },
                    .leading => {
                        if (leading) {
                            if (get_whitespace_char(cell_type, next_cell_type)) |c|
                                cell.cell.char.grapheme = c;
                        }
                    },
                    .eol => {
                        if (cell_type == .eol)
                            cell.cell.char.grapheme = char.eol;
                    },
                    .tabs => {
                        if (cell_type == .tab or cell_type == .extension) {
                            if (get_whitespace_char(cell_type, next_cell_type)) |c|
                                cell.cell.char.grapheme = c;
                        }
                    },
                    .external => {
                        if (leading) {
                            if (get_whitespace_char(cell_type, next_cell_type)) |c|
                                cell.cell.char.grapheme = c;
                        }
                        if (cell_type == .eol)
                            cell.cell.char.grapheme = char.eol;
                        if (cell_type == .tab or cell_type == .extension) {
                            if (get_whitespace_char(cell_type, next_cell_type)) |c|
                                cell.cell.char.grapheme = c;
                        }
                    },
                    .visible => {
                        if (get_whitespace_char(cell_type, next_cell_type)) |c|
                            cell.cell.char.grapheme = c;
                    },
                    .full => {
                        cell.cell.char.grapheme = get_whitespace_char(cell_type, next_cell_type) orelse switch (cell_type) {
                            .eol => char.eol,
                            .empty => "_",
                            else => "#",
                        };
                    },
                    .none => {},
                }
                if (tab_error) {
                    cell.set_style_fg(theme.editor_error);
                    if (get_whitespace_char(cell_type, next_cell_type)) |c|
                        cell.cell.char.grapheme = c;
                } else {
                    cell.set_style_fg(theme.editor_whitespace);
                }
                _ = self.plane.putc(&cell) catch {};
            }
            var eol = cell_map.cols;
            while (eol > 0) : (eol -= 1)
                switch (cell_map.get_yx(y, eol).cell_type) {
                    .empty => continue,
                    .eol => break,
                    else => eol = 1,
                };
            if (eol > 0) {
                var trailing = eol;
                while (trailing > 0) : (trailing -= 1) {
                    const cell_map_entry = cell_map.get_yx(y, trailing);
                    switch (cell_map_entry.cell_type) {
                        .space, .tab, .extension, .eol, .empty => {},
                        .character => {
                            trailing += 1;
                            break;
                        },
                    }
                    if (cell_map_entry.cursor)
                        break;
                }
                for (trailing..eol) |x| {
                    const cell_type = cell_map.get_yx(y, x).cell_type;
                    const next_cell_type = cell_map.get_yx(y, x + 1).cell_type;
                    self.plane.cursor_move_yx(@intCast(y), @intCast(x));
                    var cell = self.plane.cell_init();
                    _ = self.plane.at_cursor_cell(&cell) catch return;
                    cell.cell.char.grapheme = get_whitespace_char(cell_type, next_cell_type) orelse continue;
                    cell.set_style_fg(theme.editor_error);
                    _ = self.plane.putc(&cell) catch {};
                }
            }
        }
    }

    fn get_whitespace_char(cell_type: CellType, next_cell_type: CellType) ?[]const u8 {
        const char = whitespace.char;
        return switch (cell_type) {
            .space => char.visible,
            .tab => if (next_cell_type != .extension) char.tab_end else char.tab_begin,
            .extension => if (next_cell_type != .extension) char.tab_end else char.tab_begin,
            else => null,
        };
    }

    fn style_cache_lookup(theme: *const Widget.Theme, cache: *StyleCache, scope: []const u8) ?Widget.Theme.Token {
        const key = @intFromPtr(scope.ptr);
        return if (cache.get(key)) |sty| ret: {
            break :ret sty;
        } else ret: {
            const sty = tui.find_scope_style(theme, scope) orelse null;
            cache.put(key, sty) catch {};
            break :ret sty;
        };
    }

    pub fn get_diff_lines(self: *Self, first_row: usize, lines: []?DiffLine) void {
        @memset(lines, null);
        const syn = self.syntax orelse return;
        const Ctx = struct {
            first_row: usize,
            lines: []?DiffLine,
            fn cb(ctx: *@This(), range: syntax.Range, scope: []const u8, _: u32, idx: usize, _: i32, _: u32, _: *const syntax.Node) error{Stop}!void {
                if (idx > 0) return;
                const kind = diff_line_kind(range, scope) orelse return;
                for (range.start_point.row..range.end_point.row + 1) |row| {
                    if (row < ctx.first_row or row - ctx.first_row >= ctx.lines.len) continue;
                    ctx.lines[row - ctx.first_row] = kind;
                }
            }
        };
        var ctx: Ctx = .{ .first_row = first_row, .lines = lines };
        const range: syntax.Range = .{
            .start_point = .{ .row = @intCast(first_row), .column = 0 },
            .end_point = .{ .row = @intCast(first_row + lines.len), .column = 0 },
            .start_byte = 0,
            .end_byte = 0,
        };
        syn.render(&ctx, Ctx.cb, syntax_validator.Validator(*Ctx), range, tui.config().syntax_injection_depth) catch {};
    }

    pub fn style_lookup(self: *Self, theme_: ?*const Widget.Theme, scope: []const u8) ?Widget.Theme.Token {
        const theme = theme_ orelse return null;
        const cache = &(self.style_cache orelse return null);
        return style_cache_lookup(theme, cache, scope);
    }

    inline fn is_point_in_selection(self: *const Self, sel_: anytype, y_: i32, x_: i32) bool {
        const y: u32 = if (y_ < 0) return false else @intCast(y_);
        const x: u32 = if (x_ < 0) return false else @intCast(x_);
        const sel = sel_;
        const row = self.view.row + y;
        const col = self.view.col + x;
        const b_col: usize = if (sel.begin.row < row) 0 else sel.begin.col;
        const e_col: usize = if (row < sel.end.row) std.math.maxInt(u32) else sel.end.col;
        return sel.begin.row <= row and row <= sel.end.row and b_col <= col and col < e_col;
    }

    pub fn is_point_in_any_selection(self: *const Self, y: i32, x: i32) bool {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            if (cursel.selection) |sel_| {
                var sel = sel_;
                sel.normalize();
                if (self.is_point_in_selection(sel, y, x)) return true;
            };
        return false;
    }

    pub fn has_selection(self: *const Self) bool {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            if (cursel.selection) |_| return true;
        return false;
    }

    inline fn is_point_before_selection(self: *const Self, sel_: anytype, y_: i32, x_: i32) bool {
        const y: u32 = if (y_ < 0) return true else @intCast(y_);
        const sel = sel_;
        const row = self.view.row + y;
        if (row < sel.begin.row) return true;
        const x: u32 = if (x_ < 0) return true else @intCast(x_);
        const col = self.view.col + x;
        return row == sel.begin.row and col < sel.begin.col;
    }

    inline fn screen_cursor(self: *const Self, cursor: *const Cursor) ?Cursor {
        return if (self.view.is_visible(cursor)) .{
            .row = cursor.row - self.view.row,
            .col = cursor.col - self.view.col,
        } else null;
    }

    inline fn drawn_cursor(self: *const Self, cursor: *const Cursor) ?Cursor {
        if (!self.is_row_drawn(cursor.row)) return null;
        if (cursor.col < self.view.col or cursor.col >= self.view.col + self.draw_cols()) return null;
        return .{ .row = cursor.row - self.view.row, .col = cursor.col - self.view.col };
    }

    inline fn is_row_drawn(self: *const Self, row: usize) bool {
        return self.view.row <= row and row < self.view.row + self.draw_rows();
    }

    inline fn screen_pos_y(self: *Self) usize {
        return self.primary.row - self.view.row;
    }

    inline fn screen_pos_x(self: *Self) usize {
        return self.primary.col - self.view.col;
    }

    fn update_event(self: *Self) !void {
        const primary = self.get_primary();
        const dirty = if (self.buffer) |buf| buf.is_dirty() else false;

        const root: ?Buffer.Root = self.buf_root() catch null;
        const eol_mode = self.buf_eol_mode() catch .lf;
        const utf8_sanitized = self.buf_utf8_sanitized() catch false;
        const lines = if (root) |root_| root_.lines() else 0;

        if (token_from(self.last.root) != token_from(root)) {
            try self.send_editor_update();
            if (self.buffer) |buf| {
                buf.update_longest_line_length(self.metrics) catch |e| switch (e) {
                    else => self.logger.err("update_longest_line_length", e),
                };
            }
        }

        if (self.last.eol_mode != eol_mode or self.last.utf8_sanitized != utf8_sanitized or self.last.indent_mode != self.indent_mode)
            try self.send_editor_eol_mode(eol_mode, utf8_sanitized, self.indent_mode);

        if (self.last.dirty != dirty)
            try self.send_editor_dirty(dirty);

        const file_state: Buffer.FileState = if (self.buffer) |buf| buf.file_state else .in_sync;
        if (self.last.file_state != file_state)
            try self.send_editor_file_state(file_state);

        if (self.matches.items.len != self.last.matches and self.match_token == self.match_done_token) {
            try self.send_editor_match(self.matches.items.len);
            self.last.matches = self.matches.items.len;
        }

        if (self.cursels.items.len != self.last.cursels) {
            try self.send_editor_cursels(self.cursels.items.len);
            self.last.cursels = self.cursels.items.len;
        }

        if (lines != self.last.lines or !primary.cursor.eql(self.last.primary.cursor)) {
            self.maybe_clear_info_box();
            try self.send_editor_pos(lines, &primary.cursor);
        }

        if (primary.selection) |primary_selection_| {
            var primary_selection = primary_selection_;
            primary_selection.normalize();
            if (self.last.primary.selection) |last_selection_| {
                var last_selection = last_selection_;
                last_selection.normalize();
                if (!primary_selection.eql(last_selection))
                    try self.send_editor_selection_changed(primary_selection);
            } else try self.send_editor_selection_added(primary_selection);
        } else if (self.last.primary.selection) |_|
            try self.send_editor_selection_removed();

        if (lines != self.last.lines or !self.view.eql(self.last.view)) {
            self.refresh_info_box();
            try self.send_editor_view(lines, self.view);
        }

        self.last.view = self.view;
        self.last.lines = lines;
        self.last.primary = primary.*;
        self.last.dirty = dirty;
        self.last.file_state = file_state;
        self.last.root = root;
        self.last.eol_mode = eol_mode;
        self.last.utf8_sanitized = utf8_sanitized;
        self.last.indent_mode = self.indent_mode;
    }

    fn send_editor_pos(self: *const Self, lines: usize, cursor: *const Cursor) !void {
        _ = try self.handlers.msg(.{ "E", "pos", lines, cursor.row, cursor.col });
    }

    fn send_editor_match(self: *const Self, matches: usize) !void {
        _ = try self.handlers.msg(.{ "E", "match", matches });
    }

    fn send_editor_cursels(self: *const Self, cursels: usize) !void {
        _ = try self.handlers.msg(.{ "E", "cursels", cursels });
    }

    fn send_editor_selection_added(self: *const Self, sel: Selection) !void {
        return self.send_editor_selection_changed(sel);
    }

    fn send_editor_selection_changed(self: *const Self, sel: Selection) !void {
        _ = try self.handlers.msg(.{ "E", "sel", sel.begin.row, sel.begin.col, sel.end.row, sel.end.col });
    }

    fn send_editor_selection_removed(self: *const Self) !void {
        _ = try self.handlers.msg(.{ "E", "sel", "none" });
    }

    fn send_editor_view(self: *const Self, lines: usize, view: View) !void {
        _ = try self.handlers.msg(.{ "E", "view", lines, view.rows, view.row });
    }

    fn send_editor_modified(self: *Self) !void {
        try self.send_editor_cursel_msg("modified", self.get_primary());
    }

    pub fn send_editor_jump_source(self: *Self) !void {
        try self.send_editor_cursel_msg("jump_source", self.get_primary());
    }

    fn send_editor_jump_destination(self: *Self) !void {
        try self.send_editor_cursel_msg("jump_destination", self.get_primary());
    }

    fn send_editor_cursel_msg(self: *Self, tag: []const u8, cursel: *CurSel) !void {
        const c = cursel.cursor;
        _ = try if (cursel.selection) |s|
            self.handlers.msg(.{ "E", "location", tag, c.row, c.col, s.begin.row, s.begin.col, s.end.row, s.end.col })
        else
            self.handlers.msg(.{ "E", "location", tag, c.row, c.col });
    }

    fn send_editor_open(self: *const Self, file_path: []const u8, file_exists: bool, file_type: []const u8, file_icon: []const u8, file_color: u24, auto_save: bool) !void {
        _ = try self.handlers.msg(.{ "E", "open", file_path, file_exists, file_type, file_icon, file_color, auto_save });
    }

    fn send_editor_save(self: *const Self, file_path: []const u8, auto_save: bool) !void {
        _ = try self.handlers.msg(.{ "E", "save", file_path, auto_save });
        if (!self.has_language_server()) return;
        if (self.buffer) |buffer| buffer_lsp.sync(buffer) catch {};
        project_manager.did_save(file_path) catch {};
    }

    fn send_editor_dirty(self: *const Self, file_dirty: bool) !void {
        _ = try self.handlers.msg(.{ "E", "dirty", file_dirty });
    }

    fn send_editor_file_state(self: *const Self, file_state: Buffer.FileState) !void {
        _ = try self.handlers.msg(.{ "E", "file_state", file_state });
    }

    fn send_editor_auto_save(self: *const Self, auto_save: bool) !void {
        _ = try self.handlers.msg(.{ "E", "auto_save", auto_save });
    }

    fn token_from(p: ?*const anyopaque) usize {
        return if (p) |p_| @intFromPtr(p_) else 0;
    }

    fn send_editor_update(self: *const Self) !void {
        _ = try self.handlers.msg(.{ "E", "update" });
        if (self.buffer) |buffer| {
            if (self.has_language_server())
                try buffer_lsp.sync(buffer);
            auto_save_buffer(buffer, .on_document_change);
        }
    }

    pub fn vcs_content_update(self: *const Self) !void {
        _ = try self.handlers.msg(.{ "E", "update" });
    }

    fn send_editor_eol_mode(self: *const Self, eol_mode: Buffer.EolMode, utf8_sanitized: bool, indent_mode: IndentMode) !void {
        _ = try self.handlers.msg(.{ "E", "eol_mode", eol_mode, utf8_sanitized, indent_mode });
    }

    fn maybe_clear_info_box(self: *Self) void {
        if (self.info_box_state) |state| {
            const cursor = self.get_primary().cursor;
            var sel = state.range.to_selection();
            sel.end.col += 1;
            if (cursor.within(sel))
                return;
        }
        return self.clear_info_box();
    }

    fn clear_info_box(self: *Self) void {
        if (self.info_box_layer) |layer| {
            layer.deinit(self.allocator);
            self.info_box_layer = null;
            self.info_box_state = null;
            self.clear_matches();
        }
    }

    const info_box_widget_type: Widget.Type = .info_box;
    fn get_info_box(self: *Self) !*info_view {
        const layer = self.info_box_layer orelse blk: {
            const new_layer = try tui.WidgetLayerBox.create(self.allocator, self.plane, .{ .name = "editor_info.layer" });
            new_layer.blend = .src_over_blur;
            new_layer.alpha = tui.palette_opacity();
            new_layer.radius = 8;
            new_layer.shadow = .{};
            errdefer new_layer.deinit(self.allocator);
            const inner = try info_view.create_widget_type(self.allocator, new_layer.inner_plane(), info_box_widget_type);
            new_layer.set(inner);
            info_view.bind_layer(new_layer);
            self.info_box_layer = new_layer;
            break :blk new_layer;
        };
        const w = layer.widget();
        const info_ = if (w.get(@typeName(info_view))) |w_| w_.dynamic_cast(info_view) orelse null else null;
        const info = info_ orelse @panic("Editor.get_info_box");
        return info;
    }

    pub fn refresh_info_box(self: *Self) void {
        if (self.info_box_state) |*state| state.visible = self.place_info_box(state.range);
    }

    fn place_info_box(self: *Self, range: Match) bool {
        const layer = self.info_box_layer orelse return false;
        const info = self.get_info_box() catch return false;
        const begin = range.begin;
        const end_row = if (range.end.row > begin.row and range.end.col == 0) range.end.row - 1 else range.end.row;
        const view_end = self.view.row + self.view.rows;
        if (self.view.rows == 0 or end_row < self.view.row or begin.row >= view_end) return false;
        if (begin.col < self.view.col or begin.col >= self.view.col + self.view.cols) return false;
        const top: usize = @intCast(@max(0, self.plane.abs_y()));
        const bottom = top + self.plane.dim_y();
        const x = @as(usize, @intCast(@max(0, self.plane.abs_x()))) + begin.col - self.view.col;
        const above_end = top + (begin.row -| self.view.row);
        const start = if (end_row < view_end) top + end_row - self.view.row + 1 else bottom;
        var rows: info_view.BoxRows = .{ .start = start, .below = bottom -| start, .above_end = above_end, .above = above_end -| top };
        if (rows.below == 0 and rows.above == 0)
            rows = .{ .start = above_end + 1, .below = bottom -| (above_end + 1), .above_end = above_end, .above = 0 };
        if (tui.mainview()) |mv| info.link_line_area = mv.editor_area_of(self.plane);
        _ = info.place_box(layer, .{ .before = x, .after = x + 1, .side_rows = rows, .fallback_x = x + 1, .fallback_rows = rows }) catch {};
        return true;
    }

    fn update_file_link_highlight(self: *Self) void {
        var retry = false;
        defer self.last_hover_pos = if (retry) null else self.hover_pos;
        const pos = self.hover_pos orelse {
            self.file_link_highlight = null;
            return;
        };

        if (self.last_hover_pos) |last| if (last.row == pos.row and last.col == pos.col)
            return;

        const cursor: Cursor = .{ .row = pos.row, .col = pos.col };
        if (self.file_link_highlight) |match| if (!cursor.within(match.to_selection())) {
            self.file_link_highlight = null;
        };

        if (self.file_link_highlight != null)
            return;

        if (self.get_file_link_at_cursor(self.allocator, cursor)) |result| {
            const link, const sel = result;
            defer link.deinit(self.allocator);
            switch (link) {
                .dir => {},
                .url => self.file_link_highlight = Match.from_selection(sel),
                .file => |f| switch (tui.probe_link(f.path)) {
                    .text_file => self.file_link_highlight = Match.from_selection(sel),
                    .unknown => retry = true,
                    .other => {},
                },
            }
        } else self.file_link_highlight = null;
    }

    pub fn set_hover_content(self: *Self, range: Match, kind: info_view.Kind, content: []const u8) !void {
        const diag_sel = if (self.hover_request) |pos| self.first_diagnostic_at(pos) else null;
        const box_range = if (content.len == 0 and diag_sel != null) Match.from_selection(diag_sel.?) else range;
        self.add_hover_highlight(box_range);
        if (content.len == 0 and diag_sel == null) {
            self.clear_info_box();
            return;
        }
        const info = try self.get_info_box();
        info.clear();
        info.scroller.jump_left_to(0);
        try self.append_hover_info(info, kind, content);
        self.info_box_state = .{
            .range = box_range,
            .visible = self.place_info_box(box_range),
        };
    }

    pub fn set_hover_panel_content(self: *Self, kind: info_view.Kind, content: []const u8) !void {
        const has_diag = if (self.hover_request) |pos| self.first_diagnostic_at(pos) != null else false;
        if (content.len == 0 and !has_diag) return;
        const mv = tui.mainview() orelse return;
        const info = try mv.show_info_panel();
        info.clear();
        info.scroller.scroll(.top);
        info.scroller.jump_left_to(0);
        try self.append_hover_info(info, kind, content);
        tui.need_render(@src());
    }

    fn show_hover_diagnostics(self: *Self, pos: Cursor) bool {
        self.hover_request = pos;
        if (self.first_diagnostic_at(pos) == null) return false;
        switch (tui.config().hover_info_mode) {
            .box => self.set_hover_content(.{}, .plaintext, "") catch return false,
            .panel => self.set_hover_panel_content(.plaintext, "") catch return false,
        }
        return true;
    }

    fn first_diagnostic_at(self: *const Self, pos: Cursor) ?Selection {
        for (self.diagnostics.items) |*diag| if (diag.contains(pos)) return diag.sel;
        return null;
    }

    fn append_hover_info(self: *Self, info: *info_view, kind: info_view.Kind, content: []const u8) !void {
        var first = true;
        if (self.hover_request) |pos| for (self.diagnostics.items) |*diag| if (diag.contains(pos)) {
            if (!first) try info.append_content(.markdown, "---");
            first = false;
            try self.append_diagnostic_info(info, diag);
        };
        if (content.len > 0) {
            if (!first) try info.append_content(.markdown, "---");
            try info.append_content(kind, content);
        }
    }

    fn append_diagnostic_info(self: *Self, info: *info_view, diag: *const Diagnostic) !void {
        var md: std.Io.Writer.Allocating = .init(self.allocator);
        defer md.deinit();
        try md.writer.print("**{t}** `{s}`", .{ diag.get_severity(), diag.source });
        if (!std.mem.eql(u8, diag.code, "none")) {
            if (diag.code_href.len > 0)
                try md.writer.print(" [`{s}`](<{s}>)", .{ diag.code, diag.code_href })
            else
                try md.writer.print(" `{s}`", .{diag.code});
        }
        if (diag.rendered.len > 0) {
            try md.writer.writeAll("\n\n");
            try project_manager.write_code_fence(&md.writer, "", std.mem.trimEnd(u8, diag.rendered, "\n"));
            try info.append_markdown(md.written(), .locations);
        } else {
            try info.append_content(.markdown, md.written());
            try info.append_content(.plaintext, diag.message);
        }

        var related: std.Io.Writer.Allocating = .init(self.allocator);
        defer related.deinit();
        var iter = diag.related;
        var len = cbor.decodeArrayHeader(&iter) catch 0;
        while (len > 0) : (len -= 1) {
            var file_path: []const u8 = undefined;
            var line: usize = 0;
            var character: usize = 0;
            var message: []const u8 = undefined;
            if (!(cbor.matchValue(&iter, .{ cbor.extract(&file_path), cbor.extract(&line), cbor.extract(&character), cbor.extract(&message) }) catch false)) break;
            if (related.written().len > 0) try related.writer.writeAll("\\\n");
            var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            var text_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
            const text = std.fmt.bufPrint(&text_buf, "{s}:{d}:{d}", .{ project_manager.normalize_file_path(file_path, &file_path_buf), line + 1, character + 1 }) catch file_path;
            try related.writer.writeByte('[');
            try richdoc.markdown.write_escaped(&related.writer, text);
            try related.writer.writeAll("](");
            try link_dispatch.write_file_href(&related.writer, file_path, line + 1, character + 1);
            try related.writer.writeAll("): ");
            try richdoc.markdown.write_escaped(&related.writer, std.mem.trimEnd(u8, message, "\n"));
        }
        if (related.written().len > 0) try info.append_content(.markdown, related.written());
    }

    fn clamp_abs_offset(self: *Self, abs: bool, offset: usize, now: std.Io.Timestamp) void {
        var dest: View = self.view;
        dest.clamp_offset(&self.get_primary().cursor, abs, offset);
        self.update_scroll_dest_abs(dest.row, now);
        if (dest.col != self.view.col) self.hscroll_anim.jump_to(.at(dest.col));
        self.view.col = dest.col;
    }

    fn clamp_abs(self: *Self, abs: bool, now: std.Io.Timestamp) void {
        self.clamp_abs_offset(abs, 0, now);
    }

    pub inline fn clamp(self: *Self, now: std.Io.Timestamp) void {
        self.clamp_abs(false, now);
    }

    inline fn clamp_offset(self: *Self, offset: usize, now: std.Io.Timestamp) void {
        self.clamp_abs_offset(false, offset, now);
    }

    fn clamp_mouse(self: *Self, now: std.Io.Timestamp) void {
        self.clamp_abs(true, now);
    }

    fn clear_all_cursors(self: *Self) void {
        self.cursels.clearRetainingCapacity();
    }

    fn cursor_count(self: *const Self) usize {
        var count: usize = 0;
        for (self.cursels.items[0..]) |*cursel| if (cursel.*) |_| {
            count += 1;
        };
        return count;
    }

    fn cursor_at(self: *const Self, cursor: Cursor) ?usize {
        for (self.cursels.items[0..], 0..) |*cursel, i| if (cursel.*) |*result|
            if (cursor.eql(result.cursor))
                return i;
        return null;
    }

    fn remove_cursor_at(self: *const Self, cursor: Cursor) bool {
        if (self.cursor_at(cursor)) |i| {
            if (self.cursor_count() > 1) // refuse to remove the last cursor
                self.cursels.items[i] = null;
            return true; // but return true anyway to indicate a cursor was found
        } else return false;
    }

    fn collapse_duplicate_cursors(self: *Self) void {
        const cursels = self.cursels.items;
        var idx = cursels.len;
        while (idx > 1) {
            idx -= 1;
            const cursel = cursels[idx] orelse continue;
            if (!cursel.is_cursor_only()) continue;
            for (cursels[0..idx]) |*other_| if (other_.*) |other|
                if (other.is_cursor_only() and other.cursor.eql(cursel.cursor)) {
                    other_.* = null;
                };
        }
    }

    fn collapse_cursors(self: *Self) void {
        const frame = tracy.initZone(@src(), .{ .name = "collapse cursors" });
        defer frame.deinit();
        var old = self.cursels;
        defer old.deinit(self.allocator);
        self.cursels = CurSel.List.initCapacity(self.allocator, old.items.len) catch @panic("OOM collapse_cursors");
        if (old.items.len == 0) return; // nothing to collapse
        var a_idx = old.items.len - 1;
        while (a_idx > 0) : (a_idx -= 1) if (old.items[a_idx]) |*a| {
            var b_idx = a_idx - 1;
            while (true) : ({
                if (b_idx == 0) break else b_idx -= 1;
            }) if (old.items[b_idx]) |*b| {
                const b_cursor = b.cursor;
                if (b.selection) |b_sel| {
                    if (a.merge(b_sel)) {
                        old.items[b_idx] = null;
                        continue;
                    }
                }
                if (a.selection) |*a_sel| if (b_cursor.within(a_sel.*)) {
                    if (b.selection) |b_sel| a_sel.expand(b_sel);
                    old.items[b_idx] = null;
                    continue;
                };
                if (a.cursor.eql(b_cursor))
                    old.items[b_idx] = null;
            };
        };
        for (old.items) |*item_| if (item_.*) |*item| {
            (self.cursels.addOne(self.allocator) catch @panic("OOM collapse_cursors")).* = item.*;
        };
    }

    pub fn cancel_all_selections(self: *Self) void {
        var primary = self.get_primary().*;
        primary.disable_selection(self.buf_root() catch return, self.metrics);
        self.cursels.clearRetainingCapacity();
        self.cursels.addOneAssumeCapacity().* = primary;
        for (self.matches.items) |*match_| if (match_.*) |*match| {
            match.has_selection = false;
        };
    }

    pub fn cancel_all_matches(self: *Self) void {
        self.matches.clearAndFree(self.allocator);
        self.match_type = .none;
    }

    pub fn init_matches_update(self: *Self) void {
        self.matches.clearAndFree(self.allocator);
        self.match_token += 1;
    }

    pub fn have_matches_not_of_type(self: *Self, match_type: Match.Type) bool {
        if (self.matches.items.len == 0) return false;
        return self.match_type != match_type;
    }

    pub fn clear_matches(self: *Self) void {
        self.cancel_all_matches();
        self.match_token += 1;
        self.match_done_token = self.match_token;
    }

    pub fn clear_matches_if_type(self: *Self, match_type: Match.Type) void {
        if (self.match_type == match_type)
            self.clear_matches();
    }

    pub fn sort_matches(self: *Self) void {
        const less_fn = struct {
            fn less_fn(_: void, lhs_: ?Match, rhs_: ?Match) bool {
                const lhs = lhs_ orelse return false;
                const rhs = rhs_ orelse return false;
                return if (lhs.begin.row == rhs.begin.row)
                    lhs.begin.col < rhs.begin.col
                else
                    lhs.begin.row < rhs.begin.row;
            }
        }.less_fn;
        std.mem.sort(?Match, self.matches.items, {}, less_fn);
    }

    /// The visible words ordered by proximity to the cursor, skipping the word under it.
    fn compute_jump_labels(
        root: Buffer.Root,
        cursor: Cursor,
        view: View,
        alphabet: []const u8,
        metrics: Buffer.Metrics,
        allocator: Allocator,
    ) error{OutOfMemory}![]jump_labels.Label {
        const alphabet_ = try jump_labels.sanitize_alphabet(allocator, alphabet);
        defer allocator.free(alphabet_);
        if (alphabet_.len == 0)
            return allocator.alloc(jump_labels.Label, 0);

        const cursor_word = cursor_word_bounds(root, cursor, metrics);
        var scan: WordScan = .{
            .root = root,
            .view = view,
            .cursor_word = cursor_word,
            .metrics = metrics,
            .allocator = allocator,
        };
        defer scan.deinit();
        try scan.collect();
        return assign_labels(alphabet_, scan.before.items, scan.after.items, allocator);
    }

    const CursorWord = struct { begin: Cursor, end: Cursor };

    /// The bounds of the word under the cursor, or the cursor itself when it is not on a word.
    fn cursor_word_bounds(root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) CursorWord {
        if (!is_word_char_at_cursor(root, &cursor, metrics))
            return .{ .begin = cursor, .end = cursor };

        var begin = cursor;
        move_cursor_left_until(root, &begin, is_word_boundary_left, metrics);
        var end = cursor;
        move_cursor_right_until(root, &end, is_word_boundary_right, metrics);
        end.move_right(root, metrics) catch {};
        return .{ .begin = begin, .end = end };
    }

    const WordScan = struct {
        root: Buffer.Root,
        view: View,
        cursor_word: CursorWord,
        metrics: Buffer.Metrics,
        allocator: Allocator,
        before: std.ArrayList(Cursor) = .empty,
        after: std.ArrayList(Cursor) = .empty,
        row: usize = 0,
        col: usize = 0,
        prev_is_word: bool = false,
        start: ?usize = null,

        fn deinit(self: *WordScan) void {
            self.before.deinit(self.allocator);
            self.after.deinit(self.allocator);
        }

        fn collect(self: *WordScan) error{OutOfMemory}!void {
            const row_end = @min(self.view.row + self.view.rows, self.root.lines());
            for (self.view.row..row_end) |row| try self.collect_row(row);
        }

        fn collect_row(self: *WordScan, row: usize) error{OutOfMemory}!void {
            self.row = row;
            self.col = 0;
            self.prev_is_word = false;
            self.start = null;
            self.root.walk_egc_forward(row, walker, self, self.metrics) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }

        fn walker(ctx: *anyopaque, egc: []const u8, wcwidth: usize, _: Buffer.Metrics) Buffer.Walker {
            const self: *WordScan = @ptrCast(@alignCast(ctx));
            if (egc[0] == '\n') return Buffer.Walker.stop;
            const col = self.col;
            self.col += wcwidth;
            const is_word = is_word_char(egc);
            defer self.prev_is_word = is_word;
            if (self.start) |start| {
                self.start = null;
                if (is_word)
                    self.add_candidate(.{ .row = self.row, .col = start }) catch |e| return .{ .err = e };
            }
            if (col >= self.view.col + self.view.cols) return Buffer.Walker.stop;
            if (is_word and !self.prev_is_word and col >= self.view.col)
                self.start = col;
            return Buffer.Walker.keep_walking;
        }

        fn add_candidate(self: *WordScan, word: Cursor) error{OutOfMemory}!void {
            if (!self.cursor_word.begin.right_of(word) and !word.right_of(self.cursor_word.end)) return;
            if (self.cursor_word.begin.right_of(word)) return self.before.append(self.allocator, word);
            try self.after.append(self.allocator, word);
        }
    };

    /// Alternates between the closest word after and the closest word before the cursor.
    fn assign_labels(alphabet: []const u8, before: []const Cursor, after: []const Cursor, allocator: Allocator) error{OutOfMemory}![]jump_labels.Label {
        const count = @min(before.len + after.len, alphabet.len * alphabet.len);
        const labels = try allocator.alloc(jump_labels.Label, count);
        var after_idx: usize = 0;
        var before_idx = before.len;
        for (labels, 0..) |*label, i| {
            const take_after = after_idx < after.len and (i % 2 == 0 or before_idx == 0);
            const pos = if (take_after) after[after_idx] else before[before_idx - 1];
            if (take_after) after_idx += 1 else before_idx -= 1;
            label.* = .{ .pos = pos, .text = jump_labels.label_text(alphabet, i) };
        }
        return labels;
    }

    pub fn begin_jump_labels(self: *Self) error{ Stop, OutOfMemory }![]const jump_labels.Label {
        const root = try self.buf_root();
        const alphabet = tui.config().jump_label_alphabet;
        const labels = try compute_jump_labels(root, self.get_primary().cursor, self.view, alphabet, self.metrics, self.allocator);
        self.clear_jump_labels();
        self.jump_labels_ = labels;
        self.need_render();
        return labels;
    }

    pub fn get_jump_labels(self: *const Self) []const jump_labels.Label {
        return self.jump_labels_;
    }

    pub fn set_jump_label_prefix(self: *Self, prefix: u8) void {
        self.jump_label_prefix = prefix;
        self.need_render();
    }

    pub fn clear_jump_labels(self: *Self) void {
        self.allocator.free(self.jump_labels_);
        self.jump_labels_ = &.{};
        self.jump_label_prefix = null;
    }

    /// Extends the selection to the label when there is one.
    pub fn jump_to_label(self: *Self, ctx: Context, label: jump_labels.Label) Result {
        try self.send_editor_jump_source();
        const root = self.buf_root() catch return;
        var dest = label.pos;
        dest.clamp_to_buffer(root, self.metrics);
        dest.target = dest.col;

        const primary = self.get_primary();
        if (primary.selection) |_| extend_selection_to(primary, root, self.metrics, dest);
        primary.cursor = dest;
        primary.check_selection(root, self.metrics);
        if (self.view.is_visible(&primary.cursor))
            self.clamp(ctx.now)
        else
            try self.scroll_view_center(ctx);
        try self.send_editor_jump_destination();
        self.need_render();
    }

    /// The anchor of the selection stays in place.
    fn extend_selection_to(primary: *CurSel, root: Buffer.Root, metrics: Buffer.Metrics, dest: Cursor) void {
        const sel = primary.enable_selection(root, metrics);
        var norm = sel.*;
        norm.normalize();
        if ((norm.begin.right_of(dest) and !sel.is_reversed()) or
            (dest.right_of(norm.end) and sel.is_reversed()))
            sel.reverse();
        sel.end = dest;
    }

    fn with_cursor_const(root: Buffer.Root, move: cursor_operator_const, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
        try move(root, &cursel.cursor, metrics);
    }

    fn with_cursors_const_once(self: *Self, root: Buffer.Root, move: cursor_operator_const) error{Stop}!void {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.disable_selection(root, self.metrics);
            try with_cursor_const(root, move, cursel, self.metrics);
        };
        self.collapse_cursors();
    }

    pub fn with_cursors_const_repeat(self: *Self, root: Buffer.Root, move: cursor_operator_const, ctx: Context) error{Stop}!void {
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                cursel.disable_selection(root, self.metrics);
                try with_cursor_const(root, move, cursel, self.metrics);
            };
            self.collapse_cursors();
        }
    }

    fn with_cursor_const_arg(root: Buffer.Root, move: cursor_operator_const_arg, cursel: *CurSel, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        try move(root, &cursel.cursor, ctx, metrics);
    }

    fn with_cursors_const_arg(self: *Self, root: Buffer.Root, move: cursor_operator_const_arg, ctx: Context) error{Stop}!void {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.disable_selection(root, self.metrics);
            try with_cursor_const_arg(root, move, cursel, ctx, self.metrics);
        };
        self.collapse_cursors();
    }

    fn with_cursor_and_view_const(root: Buffer.Root, move: cursor_view_operator_const, cursel: *CurSel, view: *const View, metrics: Buffer.Metrics) error{Stop}!void {
        try move(root, &cursel.cursor, view, metrics);
    }

    fn with_cursors_and_view_const(self: *Self, root: Buffer.Root, move: cursor_view_operator_const, view: *const View) error{Stop}!void {
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.disable_selection(root, self.metrics);
            with_cursor_and_view_const(root, move, cursel, view, self.metrics) catch {
                someone_stopped = true;
            };
        };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else {};
    }

    fn with_cursor(root: Buffer.Root, move: cursor_operator, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return try move(root, &cursel.cursor, allocator);
    }

    pub fn with_selection_const(root: Buffer.Root, move: cursor_operator_const, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
        const sel = cursel.enable_selection(root, metrics);
        try move(root, &sel.end, metrics);
        cursel.cursor = sel.end;
        cursel.check_selection(root, metrics);
    }

    pub fn with_selections_const_once(self: *Self, root: Buffer.Root, move: cursor_operator_const) error{Stop}!void {
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            with_selection_const(root, move, cursel, self.metrics) catch {
                someone_stopped = true;
            };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else {};
    }

    pub fn with_selections_const_repeat(self: *Self, root: Buffer.Root, move: cursor_operator_const, ctx: Context) error{Stop}!void {
        var someone_stopped = false;
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
                with_selection_const(root, move, cursel, self.metrics) catch {
                    someone_stopped = true;
                };
            self.collapse_cursors();
            if (someone_stopped) break;
        }
        return if (someone_stopped) error.Stop else {};
    }

    fn with_selection_const_arg(root: Buffer.Root, move: cursor_operator_const_arg, cursel: *CurSel, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        const sel = cursel.enable_selection(root, metrics);
        try move(root, &sel.end, ctx, metrics);
        cursel.cursor = sel.end;
        cursel.check_selection(root, metrics);
    }

    fn with_selections_const_arg(self: *Self, root: Buffer.Root, move: cursor_operator_const_arg, ctx: Context) error{Stop}!void {
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            with_selection_const_arg(root, move, cursel, ctx, self.metrics) catch {
                someone_stopped = true;
            };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else {};
    }

    fn with_selection_and_view_const(root: Buffer.Root, move: cursor_view_operator_const, cursel: *CurSel, view: *const View, metrics: Buffer.Metrics) error{Stop}!void {
        const sel = cursel.enable_selection(root, metrics);
        try move(root, &sel.end, view, metrics);
        cursel.cursor = sel.end;
    }

    fn with_selections_and_view_const(self: *Self, root: Buffer.Root, move: cursor_view_operator_const, view: *const View) error{Stop}!void {
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            with_selection_and_view_const(root, move, cursel, view, self.metrics) catch {
                someone_stopped = true;
            };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else {};
    }

    fn with_cursel_mut(self: *Self, root: Buffer.Root, op: cursel_operator_mut, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return op(self, root, cursel, allocator);
    }

    fn with_cursels_mut_once(self: *Self, root_: Buffer.Root, move: cursel_operator_mut, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = self.with_cursel_mut(root, move, cursel, allocator) catch ret: {
                someone_stopped = true;
                break :ret root;
            };
        };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else root;
    }

    fn with_cursels_mut_repeat(self: *Self, root_: Buffer.Root, move: cursel_operator_mut, allocator: Allocator, ctx: Context) error{Stop}!Buffer.Root {
        var root = root_;
        var someone_stopped = false;
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                root = self.with_cursel_mut(root, move, cursel, allocator) catch ret: {
                    someone_stopped = true;
                    break :ret root;
                };
            };
            self.collapse_cursors();
            if (someone_stopped) break;
        }
        return if (someone_stopped) error.Stop else root;
    }

    const RowOrder = enum { asc, desc };

    fn with_cursels_mut_repeat_by_row(self: *Self, root_: Buffer.Root, move: cursel_operator_mut, allocator: Allocator, ctx: Context, comptime order: RowOrder) error{Stop}!Buffer.Root {
        var sfa_buf: [256 * @sizeOf(usize)]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_alloc = sfa.allocator();
        var indices = std.ArrayList(usize).initCapacity(sfa_alloc, self.cursels.items.len) catch
            return self.with_cursels_mut_repeat(root_, move, allocator, ctx);
        defer indices.deinit(sfa_alloc);
        for (self.cursels.items, 0..) |*cursel_, i| if (cursel_.*) |_| indices.appendAssumeCapacity(i);
        std.sort.pdq(usize, indices.items, self, struct {
            fn lessThan(s: *Self, a: usize, b: usize) bool {
                const row_a = s.cursels.items[a].?.cursor.row;
                const row_b = s.cursels.items[b].?.cursor.row;
                return if (order == .asc) row_a < row_b else row_a > row_b;
            }
        }.lessThan);

        var root = root_;
        var someone_stopped = false;
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (indices.items) |idx| {
                if (self.cursels.items[idx]) |*cursel| {
                    root = self.with_cursel_mut(root, move, cursel, allocator) catch ret: {
                        someone_stopped = true;
                        break :ret root;
                    };
                }
            }
            self.collapse_cursors();
            if (someone_stopped) break;
        }
        return if (someone_stopped) error.Stop else root;
    }

    fn with_cursel_const_once_arg(root: Buffer.Root, move: cursel_operator_mut_once_arg, cursel: *CurSel, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        try move(root, cursel, ctx, metrics);
    }

    pub fn with_cursels_const_once_arg(self: *Self, root: Buffer.Root, move: cursel_operator_mut_once_arg, ctx: Context) error{Stop}!void {
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            with_cursel_const_once_arg(root, move, cursel, ctx, self.metrics) catch {
                someone_stopped = true;
            };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else {};
    }

    pub fn with_cursels_const_repeat(self: *Self, root: Buffer.Root, move: cursel_operator_const, ctx: Context) error{Stop}!void {
        var someone_stopped = false;
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
                with_cursel_const(root, move, cursel, self.metrics) catch {
                    someone_stopped = true;
                };
            self.collapse_cursors();
            if (someone_stopped) break;
        }
        return if (someone_stopped) error.Stop else {};
    }

    fn with_cursel_mut_arg(self: *Self, root: Buffer.Root, op: cursel_operator_mut_arg, cursel: *CurSel, allocator: Allocator, ctx: Context) error{Stop}!Buffer.Root {
        return op(self, root, cursel, allocator, ctx);
    }

    pub fn with_cursels_mut_once_arg(self: *Self, root_: Buffer.Root, move: cursel_operator_mut_arg, allocator: Allocator, ctx: Context) error{Stop}!Buffer.Root {
        var root = root_;
        var someone_stopped = false;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = self.with_cursel_mut_arg(root, move, cursel, allocator, ctx) catch ret: {
                someone_stopped = true;
                break :ret root;
            };
        };
        self.collapse_cursors();
        return if (someone_stopped) error.Stop else root;
    }

    fn with_cursel_const(root: Buffer.Root, op: cursel_operator_const, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
        return op(root, cursel, metrics);
    }

    pub fn with_cursels_const(self: *Self, root: Buffer.Root, move: cursel_operator_const, metrics: Buffer.Metrics) error{Stop}!void {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            with_cursel_const(root, move, cursel, metrics) catch return error.Stop;
        self.collapse_cursors();
    }

    fn nudge_insert_cursels(cursels: []?CurSel, nudge: Buffer.Nudge, exclude: *const CurSel) void {
        for (cursels) |*cursel_| if (cursel_.*) |*cursel|
            if (cursel != exclude)
                cursel.nudge_insert(nudge);
    }

    fn nudge_delete_cursels(cursels: []?CurSel, nudge: Buffer.Nudge, exclude: *const CurSel) void {
        for (cursels) |*cursel_| if (cursel_.*) |*cursel|
            if (cursel != exclude)
                if (!cursel.nudge_delete(nudge)) {
                    cursel_.* = null;
                };
    }

    const CurSelsNudger = struct {
        cursels: *CurSel.List,

        pub fn nudge_insert(self: CurSelsNudger, nudge: Buffer.Nudge, exclude: *const CurSel, _: usize) void {
            nudge_insert_cursels(self.cursels.items, nudge, exclude);
        }

        pub fn nudge_delete(self: CurSelsNudger, nudge: Buffer.Nudge, exclude: *const CurSel, _: usize) void {
            nudge_delete_cursels(self.cursels.items, nudge, exclude);
        }
    };

    pub fn nudge_insert(self: *Self, nudge: Buffer.Nudge, exclude: *const CurSel, _: usize) void {
        nudge_insert_cursels(self.cursels.items, nudge, exclude);
        for (self.matches.items) |*match_| if (match_.*) |*match|
            match.nudge_insert(nudge);
        for (self.word_changes.items) |*match_| if (match_.*) |*match|
            match.nudge_insert(nudge);
        for (self.word_deletions.items) |*deletion_| if (deletion_.*) |*deletion|
            deletion.match.nudge_insert(nudge);
        for (self.cursels_tabstops.items) |tabstop| for (tabstop) |*cursel|
            cursel.nudge_insert(nudge);
    }

    fn nudge_delete(self: *Self, nudge: Buffer.Nudge, exclude: *const CurSel, _: usize) void {
        nudge_delete_cursels(self.cursels.items, nudge, exclude);
        for (self.matches.items, 0..) |*match_, i| if (match_.*) |*match|
            if (!match.nudge_delete(nudge)) {
                self.matches.items[i] = null;
            };
        for (self.word_changes.items) |*match_| if (match_.*) |*match|
            if (!match.nudge_delete(nudge)) {
                match_.* = null;
            };
        for (self.word_deletions.items) |*deletion_| if (deletion_.*) |*deletion|
            if (!deletion.match.nudge_delete(nudge)) {
                deletion_.* = null;
            };
        outer: for (self.cursels_tabstops.items) |tabstop| for (tabstop) |*cursel|
            if (!cursel.nudge_delete(nudge)) {
                self.cancel_all_tabstops();
                break :outer;
            };
    }

    pub fn delete_selection(self: *Self, root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var sel: Selection = cursel.selection orelse return error.Stop;
        sel.normalize();
        cursel.cursor = sel.begin;
        cursel.disable_selection_normal();
        const root_, _, const trigger_char = try self.delete_range(root, cursel, sel, allocator);
        if (trigger_char) |char| self.run_triggers(cursel, char, .delete);
        return root_;
    }

    fn delete_range(self: *Self, root: Buffer.Root, cursel: *CurSel, sel: Selection, allocator: Allocator) error{Stop}!struct { Buffer.Root, Buffer.Nudge, ?u8 } {
        return delete_range_nudged(self, root, cursel, sel, allocator, self.metrics);
    }

    fn delete_range_nudged(nudger: anytype, root: Buffer.Root, cursel: *CurSel, sel: Selection, allocator: Allocator, metrics: Buffer.Metrics) error{Stop}!struct { Buffer.Root, Buffer.Nudge, ?u8 } {
        var size: usize = 0;
        const root_, const trigger_char = try root.delete_range_char(sel, allocator, &size, metrics);
        const nudge: Buffer.Nudge = .delete(sel, root, root_, metrics);
        _ = cursel.cursor.nudge_delete(nudge);
        nudger.nudge_delete(nudge, cursel, size);
        return .{ root_, nudge, trigger_char };
    }

    fn delete_to(self: *Self, move: cursor_operator_const, root_: Buffer.Root, allocator: Allocator) error{Stop}!Buffer.Root {
        var all_stop = true;
        var root = root_;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |_| {
                root = self.delete_selection(root, cursel, allocator) catch continue;
                all_stop = false;
                continue;
            }
            with_selection_const(root, move, cursel, self.metrics) catch continue;
            root = self.delete_selection(root, cursel, allocator) catch continue;
            all_stop = false;
        };

        if (all_stop)
            return error.Stop;
        return root;
    }

    const cursor_predicate = *const fn (root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) bool;
    pub const cursor_operator_const = *const fn (root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void;
    const cursor_operator_const_arg = *const fn (root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void;
    pub const cursel_operator_mut_once_arg = *const fn (root: Buffer.Root, cursel: *CurSel, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void;
    const cursor_view_operator_const = *const fn (root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) error{Stop}!void;
    const cursel_operator_const = *const fn (root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void;
    const cursor_operator = *const fn (root: Buffer.Root, cursor: *Cursor, allocator: Allocator) error{Stop}!Buffer.Root;
    const cursel_operator = *const fn (root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root;
    const cursel_operator_mut = *const fn (self: *Self, root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root;
    const cursel_operator_mut_arg = *const fn (self: *Self, root: Buffer.Root, cursel: *CurSel, allocator: Allocator, ctx: Context) error{Stop}!Buffer.Root;

    pub fn is_non_word_char(c: []const u8) bool {
        if (c.len == 0) return true;
        return switch (c[0]) {
            ' ' => true,
            '=' => true,
            '"' => true,
            '\'' => true,
            '\t' => true,
            '\n' => true,
            '/' => true,
            '\\' => true,
            '*' => true,
            ':' => true,
            '.' => true,
            ',' => true,
            '(' => true,
            ')' => true,
            '{' => true,
            '}' => true,
            '[' => true,
            ']' => true,
            ';' => true,
            '|' => true,
            '!' => true,
            '?' => true,
            '&' => true,
            '@' => true,
            '-' => true,
            '<' => true,
            '>' => true,
            else => false,
        };
    }

    pub fn is_word_char(c: []const u8) bool {
        return !is_non_word_char(c);
    }

    fn is_word_char_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return cursor.test_at(root, is_word_char, metrics);
    }

    pub fn is_non_word_char_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return cursor.test_at(root, is_non_word_char, metrics);
    }

    pub fn is_word_boundary_left(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        if (cursor.col == 0)
            return true;
        if (is_non_word_char_at_cursor(root, cursor, metrics))
            return false;
        var next = cursor.*;
        next.move_left(root, metrics) catch return true;
        if (is_non_word_char_at_cursor(root, &next, metrics))
            return true;
        return false;
    }

    pub fn is_whitespace(c: []const u8) bool {
        return (c.len == 0) or (c[0] == ' ') or (c[0] == '\t');
    }

    pub fn is_whitespace_or_eol(c: []const u8) bool {
        return is_whitespace(c) or c[0] == '\n';
    }

    pub fn is_whitespace_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return cursor.test_at(root, is_whitespace, metrics);
    }

    pub fn is_whitespace_or_eol_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return cursor.test_at(root, is_whitespace_or_eol, metrics);
    }

    pub fn is_non_whitespace_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return !cursor.test_at(root, is_whitespace, metrics);
    }

    pub fn is_non_whitespace_or_eol_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        return !cursor.test_at(root, is_whitespace_or_eol, metrics);
    }

    pub fn is_word_boundary_left_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        if (is_whitespace_at_cursor(root, cursor, metrics)) return false;
        var next = cursor.*;
        next.move_left(root, metrics) catch return true;

        const next_is_whitespace = is_whitespace_at_cursor(root, &next, metrics);
        if (next_is_whitespace) return true;

        const curr_is_non_word = is_non_word_char_at_cursor(root, cursor, metrics);
        const next_is_non_word = is_non_word_char_at_cursor(root, &next, metrics);
        return curr_is_non_word != next_is_non_word;
    }

    fn is_non_word_boundary_left(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        if (cursor.col == 0)
            return true;
        if (is_word_char_at_cursor(root, cursor, metrics))
            return false;
        var next = cursor.*;
        next.move_left(root, metrics) catch return true;
        if (is_word_char_at_cursor(root, &next, metrics))
            return true;
        return false;
    }

    pub fn is_word_boundary_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        const line_width = root.line_width(cursor.row, metrics) catch return true;
        if (cursor.col >= line_width)
            return true;
        if (is_non_word_char_at_cursor(root, cursor, metrics))
            return false;
        var next = cursor.*;
        next.move_right(root, metrics) catch return true;
        if (is_non_word_char_at_cursor(root, &next, metrics))
            return true;
        return false;
    }

    pub fn is_word_boundary_right_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        if (is_whitespace_at_cursor(root, cursor, metrics)) return false;
        var next = cursor.*;
        next.move_right(root, metrics) catch return true;

        const next_is_whitespace = is_whitespace_at_cursor(root, &next, metrics);
        if (next_is_whitespace) return true;

        const curr_is_non_word = is_non_word_char_at_cursor(root, cursor, metrics);
        const next_is_non_word = is_non_word_char_at_cursor(root, &next, metrics);
        return curr_is_non_word != next_is_non_word;
    }

    fn is_non_word_boundary_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        const line_width = root.line_width(cursor.row, metrics) catch return true;
        if (cursor.col >= line_width)
            return true;
        if (is_word_char_at_cursor(root, cursor, metrics))
            return false;
        var next = cursor.*;
        next.move_right(root, metrics) catch return true;
        if (is_word_char_at_cursor(root, &next, metrics))
            return true;
        return false;
    }

    fn is_eol_left(_: Buffer.Root, cursor: *const Cursor, _: Buffer.Metrics) bool {
        if (cursor.col == 0)
            return true;
        return false;
    }

    pub fn is_eol_right(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        const line_width = root.line_width(cursor.row, metrics) catch return true;
        if (cursor.col >= line_width)
            return true;
        return false;
    }

    fn is_eol_right_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        const line_width = root.line_width(cursor.row, metrics) catch return true;
        if (line_width == 0) return true;
        if (cursor.col >= line_width - 1)
            return true;
        return false;
    }

    fn is_eol_vim(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics) bool {
        const line_width = root.line_width(cursor.row, metrics) catch return true;
        if (line_width == 0) return true;
        if (cursor.col >= line_width)
            return true;
        return false;
    }

    pub fn move_cursor_left(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        try cursor.move_left(root, metrics);
    }

    pub fn move_cursor_left_until(root: Buffer.Root, cursor: *Cursor, pred: cursor_predicate, metrics: Buffer.Metrics) void {
        while (!pred(root, cursor, metrics))
            move_cursor_left(root, cursor, metrics) catch return;
    }

    fn move_cursor_left_unless(root: Buffer.Root, cursor: *Cursor, pred: cursor_predicate, metrics: Buffer.Metrics) void {
        if (!pred(root, cursor, metrics))
            move_cursor_left(root, cursor, metrics) catch return;
    }

    pub fn move_cursor_begin(_: Buffer.Root, cursor: *Cursor, _: Buffer.Metrics) !void {
        cursor.move_begin();
    }

    fn smart_move_cursor_begin(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        const first = find_first_non_ws(root, cursor.row, metrics);
        return if (cursor.col == first) cursor.move_begin() else cursor.move_to(root, cursor.row, first, metrics);
    }

    pub fn move_cursor_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        try cursor.move_right(root, metrics);
    }

    pub fn move_cursor_right_until(root: Buffer.Root, cursor: *Cursor, pred: cursor_predicate, metrics: Buffer.Metrics) void {
        while (!pred(root, cursor, metrics))
            move_cursor_right(root, cursor, metrics) catch return;
    }

    fn move_cursor_right_unless(root: Buffer.Root, cursor: *Cursor, pred: cursor_predicate, metrics: Buffer.Metrics) void {
        if (!pred(root, cursor, metrics))
            move_cursor_right(root, cursor, metrics) catch return;
    }

    pub fn move_cursor_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        cursor.move_end(root, metrics);
    }

    fn move_cursor_end_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        move_cursor_right_until(root, cursor, is_eol_vim, metrics);
    }

    fn move_cursor_up(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        cursor.move_up(root, metrics) catch |e| switch (e) {
            error.Stop => cursor.move_begin(),
        };
    }

    fn move_cursor_up_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        try cursor.move_up(root, metrics);
        if (is_eol_vim(root, cursor, metrics)) try move_cursor_left_vim(root, cursor, metrics);
    }

    pub fn move_cursor_down(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        cursor.move_down(root, metrics) catch |e| switch (e) {
            error.Stop => cursor.move_end(root, metrics),
        };
    }

    fn move_cursor_down_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        try cursor.move_down(root, metrics);
        if (is_eol_vim(root, cursor, metrics)) try move_cursor_left_vim(root, cursor, metrics);
    }

    fn move_cursor_buffer_begin(_: Buffer.Root, cursor: *Cursor, _: Buffer.Metrics) !void {
        cursor.move_buffer_begin();
    }

    fn move_cursor_buffer_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        cursor.move_buffer_end(root, metrics);
    }

    fn move_cursor_page_up(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_page_up(root, view, metrics);
    }

    fn move_cursor_page_down(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_page_down(root, view, metrics);
    }

    fn move_cursor_half_page_up(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_half_page_up(root, view, metrics);
    }

    fn move_cursor_half_page_up_vim(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_half_page_up(root, view, metrics);
        if (is_eol_vim(root, cursor, metrics)) try move_cursor_left_vim(root, cursor, metrics);
    }

    fn move_cursor_half_page_down(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_half_page_down(root, view, metrics);
    }

    fn move_cursor_half_page_down_vim(root: Buffer.Root, cursor: *Cursor, view: *const View, metrics: Buffer.Metrics) !void {
        cursor.move_half_page_down(root, view, metrics);
        if (is_eol_vim(root, cursor, metrics)) try move_cursor_left_vim(root, cursor, metrics);
    }

    pub fn primary_click(self: *Self, y: c_int, x: c_int, actions: tui.MouseActions) !void {
        if (y < 0 or x < 0) return;
        const root = self.buf_root() catch return;
        if (actions.alt_click) {
            var at: Cursor = .{};
            at.move_abs(root, &self.view, @intCast(y), @intCast(x), self.metrics) catch return;
            if (self.remove_cursor_at(at))
                return;
            try self.push_cursor();
        } else {
            self.cancel_all_selections();
        }
        const primary = self.get_primary();
        primary.disable_selection(root, self.metrics);
        self.selection_mode = .char;
        try self.send_editor_jump_source();
        primary.cursor.move_abs(root, &self.view, @intCast(y), @intCast(x), self.metrics) catch return;
        self.collapse_cursors();
        self.clamp_mouse(root_mod.get_now());
        try self.send_editor_jump_destination();
        if (actions.jump) try self.open_link_or_goto_definition();
        tui.reset_input_idle_timer();
    }

    fn open_link_or_goto_definition(self: *Self) Result {
        if (self.get_file_link_at_cursor(self.allocator, self.get_primary().cursor)) |result| {
            const link, _ = result;
            defer link.deinit(self.allocator);
            switch (link) {
                .url => |url| return tui.open_url(url.url),
                .file, .dir => {},
            }
        }
        return self.goto_definition(.empty());
    }

    pub fn primary_double_click(self: *Self, y: c_int, x: c_int) !void {
        if (y < 0 or x < 0) return;
        const primary = self.get_primary();
        const root = self.buf_root() catch return;
        primary.disable_selection(root, self.metrics);
        self.selection_mode = .word;
        primary.cursor.move_abs(root, &self.view, @intCast(y), @intCast(x), self.metrics) catch return;
        self.selection_drag_initial = self.select_word_at_cursor(primary) catch |e| switch (e) {
            error.Stop => primary.to_selection_normal(),
        };
        self.collapse_cursors();
        self.clamp_mouse(root_mod.get_now());
    }

    pub fn primary_triple_click(self: *Self, y: c_int, x: c_int) !void {
        if (y < 0 or x < 0) return;
        const primary = self.get_primary();
        const root = self.buf_root() catch return;
        primary.disable_selection(root, self.metrics);
        self.selection_mode = .line;
        primary.cursor.move_abs(root, &self.view, @intCast(y), @intCast(x), self.metrics) catch return;
        blk: {
            self.select_line_at_cursor(root, primary, .exclude_eol) catch |e| switch (e) {
                error.Stop => {
                    self.selection_drag_initial = primary.to_selection_normal();
                    break :blk;
                },
            };
            self.selection_drag_initial = primary.selection;
        }
        self.collapse_cursors();
        self.clamp_mouse(root_mod.get_now());
    }

    pub fn primary_drag(self: *Self, y: c_int, x: c_int, now: std.Io.Timestamp) void {
        const y_ = if (y < 0) 0 else y;
        const x_ = if (x < 0) 0 else x;
        const primary = self.get_primary();
        const root = self.buf_root() catch return;
        const sel = primary.enable_selection(root, self.metrics);
        sel.end.move_abs(root, &self.view, @intCast(y_), @intCast(x_), self.metrics) catch return;
        if (x < 0) {
            const overshoot: usize = @intCast(-x);
            sel.end.col = sel.end.col -| overshoot;
            sel.end.target = sel.end.col;
        }
        const initial = self.selection_drag_initial orelse sel.*;
        switch (self.selection_mode) {
            .char => {},
            .word => {
                if (sel.is_reversed()) {
                    sel.begin = initial.end;
                    move_cursor_word_begin(root, &sel.end, self.metrics) catch {};
                } else {
                    sel.begin = initial.begin;
                    move_cursor_word_end(root, &sel.end, self.metrics) catch {};
                }
            },
            .line => {
                if (sel.is_reversed()) {
                    sel.begin = initial.end;
                    move_cursor_begin(root, &sel.end, self.metrics) catch {};
                } else {
                    sel.begin = initial.begin;
                    blk: {
                        move_cursor_end(root, &sel.end, self.metrics) catch break :blk;
                        move_cursor_right(root, &sel.end, self.metrics) catch {};
                    }
                }
            },
        }
        primary.cursor = sel.end;
        primary.check_selection(root, self.metrics);
        self.collapse_cursors();
        self.clamp_mouse(now);
    }

    pub fn drag_to(self: *Self, ctx: Context) Result {
        var y: i32 = 0;
        var x: i32 = 0;
        if (!try ctx.args.match(.{ tp.extract(&y), tp.extract(&x) }))
            return error.InvalidDragToArgument;
        return self.primary_drag(y, x, ctx.now);
    }
    pub const drag_to_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn secondary_click(self: *Self, y: c_int, x: c_int) !void {
        return self.primary_drag(y, x, root_mod.get_now());
    }

    pub fn secondary_drag(self: *Self, y: c_int, x: c_int) !void {
        return self.primary_drag(y, x, root_mod.get_now());
    }

    pub fn tertiary_click(self: *Self, y: c_int, x: c_int, actions: tui.MouseActions) !void {
        if (y < 0 or x < 0) return;
        const root = self.buf_root() catch return;
        self.cancel_all_selections();
        const primary = self.get_primary();
        self.selection_mode = .char;
        try self.send_editor_jump_source();
        primary.cursor.move_abs(root, &self.view, @intCast(y), @intCast(x), self.metrics) catch return;
        self.collapse_cursors();
        self.clamp_mouse(root_mod.get_now());
        try self.send_editor_jump_destination();
        if (actions.jump) try self.goto_definition(.empty());
        tui.reset_input_idle_timer();
        tui.request_paste(.primary_selection, .focus);
    }

    pub fn update_hover_pos(self: *Self, y: usize, x: usize) void {
        const pos: HoverPos = .{
            .row = self.view.row + y,
            .col = self.view.col + x,
        };
        self.hover_pos = pos;
        if (self.last_hover_pos) |last| if (last.row == pos.row and last.col == pos.col)
            return;
        tui.need_render(@src());
    }

    pub fn reset_hover_pos(self: *Self) void {
        self.hover_pos = null;
        if (self.last_hover_pos) |_|
            tui.need_render(@src());
    }

    fn update_scroll(self: *Self) void {
        self.sync_scroll_anims();
        const now_us = root_mod.get_now().toMicroseconds();
        const before = self.scroll_anim.pos;
        const cell_h = self.scroll_cell_h();
        self.scroll_anim.fit(cell_h);
        if (self.scroll_anim.animating()) self.scroll_anim.update(now_us, cell_h);
        if (!before.eql(self.scroll_anim.pos)) self.view.row = self.scroll_anim.pos.cell;
        const hbefore = self.hscroll_anim.pos;
        const cell_w = self.scroll_cell_w();
        self.hscroll_anim.fit(cell_w);
        if (self.hscroll_anim.animating()) self.hscroll_anim.update(now_us, cell_w);
        if (!hbefore.eql(self.hscroll_anim.pos)) self.view.col = self.hscroll_anim.pos.cell;
    }

    pub fn update_scroll_dest_abs(self: *Self, dest: usize, now: std.Io.Timestamp) void {
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        const root = self.buf_root() catch return;
        const max_view = if (root.lines() <= scroll_cursor_min_border_distance) 0 else root.lines() - scroll_cursor_min_border_distance;
        if (self.scroll_anim.pos.cell != self.view.row) self.scroll_anim.jump_to(.at(self.view.row));
        self.scroll_anim.glide_to(.at(@min(dest, max_view)), tui.scroll_animation_timing_at(now));
    }

    fn scroll_up_internal(self: *Self, count: usize, now: std.Io.Timestamp) void {
        var dest_row = self.scroll_anim.dest().cell;
        dest_row -|= count;
        self.update_scroll_dest_abs(dest_row, now);
    }

    fn scroll_down_internal(self: *Self, count: usize, now: std.Io.Timestamp) void {
        var dest_row = self.scroll_anim.dest().cell;
        dest_row += count;
        self.update_scroll_dest_abs(dest_row, now);
    }

    fn scroll_pageup(self: *Self, now: std.Io.Timestamp) void {
        var dest_row = self.scroll_anim.dest().cell;
        const view_rows = self.view.rows;
        dest_row = if (dest_row > view_rows) dest_row - view_rows else 0;
        self.update_scroll_dest_abs(dest_row, now);
    }

    fn scroll_pagedown(self: *Self, now: std.Io.Timestamp) void {
        var dest_row: usize = self.scroll_anim.dest().cell;
        dest_row += self.view.rows;
        self.update_scroll_dest_abs(dest_row, now);
    }

    pub fn mouse_scroll_up(self: *Self, now: std.Io.Timestamp, actions: tui.MouseActions) void {
        if (actions.alt_scroll)
            self.mouse_scroll_left(actions)
        else if (actions.fast_scroll)
            self.scroll_pageup(now)
        else
            self.scroll_up_internal(tui.config().scroll_step_vertical, now);
    }

    pub fn mouse_scroll_down(self: *Self, now: std.Io.Timestamp, actions: tui.MouseActions) void {
        if (actions.alt_scroll)
            self.mouse_scroll_right(actions)
        else if (actions.fast_scroll)
            self.scroll_pagedown(now)
        else
            self.scroll_down_internal(tui.config().scroll_step_vertical, now);
    }

    pub fn scroll_to(self: *Self, row: usize, now: std.Io.Timestamp) void {
        self.update_scroll_dest_abs(row, now);
    }

    fn scroll_view_offset(self: *Self, offset: usize, now: std.Io.Timestamp) void {
        const primary = self.get_primary();
        const row = if (primary.cursor.row > offset) primary.cursor.row - offset else 0;
        self.update_scroll_dest_abs(row, now);
    }

    pub fn scroll_view_center(self: *Self, ctx: Context) Result {
        return self.scroll_view_offset(self.view.rows / 2, ctx.now);
    }
    pub const scroll_view_center_meta: Meta = .{ .description = "Scroll cursor to center of view" };

    pub fn scroll_view_center_cycle(self: *Self, ctx: Context) Result {
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        const cursor_row = self.get_primary().cursor.row;
        self.sync_scroll_anims();
        const top = self.scroll_anim.dest().cell;
        return if (cursor_row <= top + scroll_cursor_min_border_distance)
            self.scroll_view_bottom(ctx)
        else if (cursor_row <= top + self.view.rows / 2)
            self.scroll_view_top(ctx)
        else
            self.scroll_view_offset(self.view.rows / 2, ctx.now);
    }
    pub const scroll_view_center_cycle_meta: Meta = .{ .description = "Scroll cursor to center/top/bottom of view" };

    pub fn scroll_view_top(self: *Self, ctx: Context) Result {
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        return self.scroll_view_offset(scroll_cursor_min_border_distance, ctx.now);
    }
    pub const scroll_view_top_meta: Meta = .{};

    pub fn scroll_view_bottom(self: *Self, ctx: Context) Result {
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        return self.scroll_view_offset(self.view.rows -| (scroll_cursor_min_border_distance + 1), ctx.now);
    }
    pub const scroll_view_bottom_meta: Meta = .{};

    pub fn copy_selection(root: Buffer.Root, sel: Selection, text_allocator: Allocator, metrics: Buffer.Metrics) error{ Stop, OutOfMemory }![]u8 {
        var size: usize = 0;
        _ = root.get_range(sel, null, &size, null, metrics) catch |e| switch (e) {
            error.NoSpaceLeft => @panic("copy_selection:size"), // get_range can only return NoSpaceLeft if passed a copy_buf
            else => |e_| return e_,
        };
        const buf__ = try text_allocator.alloc(u8, size);
        return (root.get_range(sel, buf__, null, null, metrics) catch |e| switch (e) {
            error.NoSpaceLeft => @panic("copy_selection:buf__"), // buf__.len does not match &size, which should be impossible
            else => |e_| return e_,
        }) orelse @panic("copy_selection:null");
    }

    pub fn get_selection(self: *const Self, sel: Selection, text_allocator: Allocator) error{ Stop, OutOfMemory }![]u8 {
        return copy_selection(try self.buf_root(), sel, text_allocator, self.metrics);
    }

    pub fn get_word_at_cursor(self: *const Self, text_allocator: Allocator) error{ Stop, OutOfMemory }![]u8 {
        const root = try self.buf_root();
        const cursor = self.get_primary().cursor;
        if (!is_word_char_at_cursor(root, &cursor, self.metrics)) return &.{};
        var sel: Selection = .{ .begin = cursor, .end = cursor };
        try move_cursor_word_begin(root, &sel.begin, self.metrics);
        try move_cursor_word_end(root, &sel.end, self.metrics);
        return self.get_selection(sel, text_allocator);
    }

    /// Returns the file link destination under the cursor, or null if none.
    /// Caller owns the `path` field in the returned Dest and must free it with `allocator`.
    pub fn get_file_link_at_cursor(self: *const Self, allocator: Allocator, cursor: Cursor) ?struct { file_link.Dest, Selection } {
        const root_ = self.buf_root() catch return null;
        const line_w = root_.line_width(cursor.row, self.metrics) catch return null;
        const line_sel: Selection = .{
            .begin = .{ .row = cursor.row, .col = 0 },
            .end = .{ .row = cursor.row, .col = line_w },
        };
        const line_text = copy_selection(root_, line_sel, self.allocator, self.metrics) catch return null;
        defer self.allocator.free(line_text);
        const byte_offset = root_.get_line_width_to_pos(cursor.row, cursor.col, self.metrics) catch return null;
        const range = file_link.find_at_point(line_text, byte_offset) orelse return null;
        const sel = Selection.from_pos(.{
            .begin = .{ .row = cursor.row, .col = range.start },
            .end = .{ .row = cursor.row, .col = range.end },
        }, root_, self.metrics);
        const dest = file_link.parse(line_text[range.start..range.end]) catch return null;
        return .{ dest.dupe(allocator) catch return null, sel };
    }

    fn copy_word_at_cursor(self: *Self, text_allocator: Allocator) ![]const u8 {
        const root = try self.buf_root();
        const primary = self.get_primary();
        const sel = if (primary.selection) |sel| sel else try self.select_word_at_cursor(primary);
        return try copy_selection(root, sel, text_allocator, self.metrics);
    }

    pub fn cut_selection(self: *Self, root: Buffer.Root, cursel: *CurSel, text_allocator: Allocator) !struct { []const u8, Buffer.Root } {
        return if (cursel.selection) |sel| ret: {
            var old_selection: Selection = sel;
            old_selection.normalize();
            const cut_text = try copy_selection(root, sel, text_allocator, self.metrics);
            if (cut_text.len > 100) {
                self.logger.print("cut:{f}...", .{std.ascii.hexEscape(cut_text[0..100], .lower)});
            } else {
                self.logger.print("cut:{f}", .{std.ascii.hexEscape(cut_text, .lower)});
            }
            break :ret .{ cut_text, try self.delete_selection(root, cursel, try self.buf_a()) };
        } else error.Stop;
    }

    fn expand_selection_to_all(root: Buffer.Root, sel: *Selection, metrics: Buffer.Metrics) !void {
        try move_cursor_buffer_begin(root, &sel.begin, metrics);
        try move_cursor_buffer_end(root, &sel.end, metrics);
    }

    pub fn insert(self: *Self, root: Buffer.Root, cursel: *CurSel, s: []const u8, allocator: Allocator) !Buffer.Root {
        cursel.check_selection(root, self.metrics);
        // insert after the selection before deleting it, so that only cursors behind the replaced text are moved
        const replaced: ?Selection = if (cursel.selection) |sel_| blk: {
            var sel = sel_;
            sel.normalize();
            cursel.cursor = sel.end;
            cursel.disable_selection_normal();
            break :blk sel;
        } else null;
        var root_ = root;
        const cursor = &cursel.cursor;
        const begin = cursel.cursor;
        cursor.row, cursor.col, root_ = try root_.insert_chars(cursor.row, cursor.col, s, allocator, self.metrics);
        cursor.target = cursor.col;
        self.nudge_insert(.insert(.{ .begin = begin, .end = cursor.* }, root, root_, self.metrics), cursel, s.len);
        if (replaced) |sel| {
            root_, _, const trigger_char = try self.delete_range(root_, cursel, sel, allocator);
            if (trigger_char) |char| self.run_triggers(cursel, char, .delete);
        }
        if (s.len > 0) self.run_triggers(cursel, s[s.len - 1], .insert);
        return root_;
    }

    pub fn insert_line_vim(self: *Self, root: Buffer.Root, cursel: *CurSel, s: []const u8, allocator: Allocator) !Buffer.Root {
        var root_ = if (cursel.selection) |_| try self.delete_selection(root, cursel, allocator) else root;
        root_, const nudge = try insert_line_vim_at(root_, &cursel.cursor, s, allocator, self.metrics);
        self.nudge_insert(nudge, cursel, s.len);
        return root_;
    }

    pub fn insert_line_vim_at(root: Buffer.Root, cursor: *Cursor, s: []const u8, allocator: Allocator, metrics: Buffer.Metrics) !struct { Buffer.Root, Buffer.Nudge } {
        const row, const col, const root_ = try root.insert_chars(cursor.row, cursor.col, s, allocator, metrics);
        cursor.target = cursor.col;
        return .{ root_, .insert(.{ .begin = cursor.*, .end = .{ .row = row, .col = col } }, root, root_, metrics) };
    }

    pub fn cut_to(self: *Self, move: cursor_operator_const, root_: Buffer.Root) !Buffer.Root {
        var all_stop = true;
        var root = root_;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |_| {
                const cut_text, root = self.cut_selection(root, cursel, clipboard.allocator) catch continue;
                clipboard.add_chunk(cut_text);
                all_stop = false;
                continue;
            }

            with_selection_const(root, move, cursel, self.metrics) catch continue;
            const cut_text, root = self.cut_selection(root, cursel, clipboard.allocator) catch continue;
            clipboard.add_chunk(cut_text);
            all_stop = false;
        };

        return if (all_stop) error.Stop else root;
    }

    pub fn cut_internal_vim(self: *Self, ctx: Context) Result {
        const primary = self.get_primary();
        const b = self.buf_for_update() catch return;
        var root = b.root;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        if (self.cursels.items.len == 1 and primary.selection == null)
            try self.select_line_at_cursor(root, primary, .include_eol);
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const cut_text, root = try self.cut_selection(root, cursel, clipboard.allocator);
            clipboard.add_chunk(cut_text);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_internal_vim_meta: Meta = .{ .description = "Cut selection or current line (internal)" };

    pub fn cut(self: *Self, ctx: Context) Result {
        const b = self.buf_for_update() catch return;
        var root = b.root;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection == null)
                try self.select_line_at_cursor(root, cursel, .include_eol);
            const cut_text, root = try self.cut_selection(root, cursel, clipboard.allocator);
            clipboard.add_chunk(cut_text);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
        try tui.clipboard_send_to_system();
    }
    pub const cut_meta: Meta = .{ .description = "Cut selection or current line" };

    pub fn copy(self: *Self, _: Context) Result {
        const root = self.buf_root() catch return;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const sel = if (cursel.selection) |sel| sel else blk: {
                try self.select_line_at_cursor(root, cursel, .include_eol);
                break :blk cursel.selection orelse continue;
            };
            clipboard.add_chunk(try copy_selection(root, sel, clipboard.allocator, self.metrics));
        };
        return tui.clipboard_send_to_system();
    }
    pub const copy_meta: Meta = .{ .description = "Copy selection to clipboard" };

    pub fn send_selection_to_terminal(self: *Self, _: Context) Result {
        const root = self.buf_root() catch return;
        const cursel = self.get_primary();
        const sel = if (cursel.selection) |sel| sel else blk: {
            try self.select_line_at_cursor(root, cursel, .include_eol);
            break :blk cursel.selection orelse return;
        };
        const text = try copy_selection(root, sel, self.allocator, self.metrics);
        defer self.allocator.free(text);
        try command.executeName("send_to_terminal", command.fmt(.{text}));
    }
    pub const send_selection_to_terminal_meta: Meta = .{ .description = "Send selection to terminal" };

    fn copy_cursel_file_name(self: *const Self) error{OutOfMemory}!void {
        const clipboard = tui.clipboard();
        clipboard.add_chunk(try clipboard.allocator.dupe(u8, self.file_path orelse "*"));
    }

    fn copy_cursel_file_name_and_location(self: *const Self, cursel: *const CurSel) error{ WriteFailed, OutOfMemory }!void {
        const clipboard = tui.clipboard();
        var buffer: std.Io.Writer.Allocating = .init(clipboard.allocator);
        defer buffer.deinit();
        const writer = &buffer.writer;

        try writer.writeAll(self.file_path orelse "*");
        const root = self.buf_root() catch return;
        if (cursel.selection) |sel_| {
            var sel = sel_;
            sel.normalize();
            if (sel.begin.row == sel.end.row)
                try writer.print(":{d}:{d}:{d}", .{
                    sel.begin.row + 1,
                    sel.begin.to_pos(root, self.metrics).col + 1,
                    sel.end.to_pos(root, self.metrics).col + 1,
                })
            else
                try writer.print(":{d}:{d}:{d}:{d}", .{
                    sel.begin.row + 1,
                    sel.begin.to_pos(root, self.metrics).col + 1,
                    sel.end.row + 1,
                    sel.end.to_pos(root, self.metrics).col + 1,
                });
        } else if (cursel.cursor.col != 0)
            try writer.print(":{d}:{d}", .{ cursel.cursor.row + 1, cursel.cursor.to_pos(root, self.metrics).col + 1 })
        else
            try writer.print(":{d}", .{cursel.cursor.row + 1});

        clipboard.add_chunk(try buffer.toOwnedSlice());
    }

    fn copy_cursels_file_name_and_location(self: *const Self) error{OutOfMemory}!void {
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            self.copy_cursel_file_name_and_location(cursel) catch return error.OutOfMemory;
    }

    pub fn open_file_links(self: *Self, ctx: Context) Result {
        const root = self.buf_root() catch return;
        const probed = ctx.args.match(.{"probed"}) catch false;
        if (!probed and self.probe_file_links(root)) return;

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            seen.deinit(self.allocator);
        }

        var sent: usize = 0;
        const mv = tui.mainview() orelse return;
        var title_buf: [256]u8 = undefined;
        const title = self.file_path orelse "";
        const stream = mv.open_filelist_stream(.terminal_links, .{
            .title = if (title.len > 0)
                std.fmt.bufPrint(&title_buf, "Links: {s}", .{title}) catch "Links"
            else
                "Links",
            .close_if_empty = true,
        }) catch return;
        const lines = root.lines();
        var row: usize = 0;
        while (row < lines) : (row += 1) {
            var line: std.Io.Writer.Allocating = .init(self.allocator);
            defer line.deinit();
            root.get_line(row, &line.writer, self.metrics) catch continue;
            const text = line.written();
            var pos: usize = 0;
            while (file_link.find_in_line(text[pos..])) |r| {
                const slice = text[pos + r.start .. pos + r.end];
                pos += r.end;
                const link = file_link.parse(slice) catch continue;
                const f = switch (link) {
                    .file => |f| f,
                    .dir, .url => continue,
                };
                const info = tui.probed(f.path) orelse continue;
                if (!info.is_text_file()) continue;
                var path_buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = project_manager.normalize_file_path(f.path, &path_buf);
                const key = std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ path, f.line orelse 0 }) catch continue;
                const gop = seen.getOrPut(self.allocator, key) catch {
                    self.allocator.free(key);
                    continue;
                };
                if (gop.found_existing) {
                    self.allocator.free(key);
                    continue;
                }
                const l = f.line orelse 0;
                const c = (f.column orelse 1) -| 1;
                const end_l = f.end_line orelse l;
                const end_c = if (f.end_column) |end_column| end_column -| 1 else c;
                tp.self_pid().send(.{ "FLS", stream, path, l, c, end_l, end_c, text }) catch {};
                sent += 1;
            }
        }
        tp.self_pid().send(.{ "FLS", stream, "done" }) catch {};
        std.log.info("buffer: {d} file link{s} found", .{ sent, if (sent != 1) "s" else "" });
    }
    pub const open_file_links_meta: Meta = .{ .description = "Open file links in this buffer" };

    fn probe_file_links(self: *Self, root: Buffer.Root) bool {
        var unknown: std.ArrayList([]const u8) = .empty;
        defer {
            for (unknown.items) |path| self.allocator.free(path);
            unknown.deinit(self.allocator);
        }
        const lines = root.lines();
        var row: usize = 0;
        while (row < lines) : (row += 1) {
            var line: std.Io.Writer.Allocating = .init(self.allocator);
            defer line.deinit();
            root.get_line(row, &line.writer, self.metrics) catch continue;
            const text = line.written();
            var pos: usize = 0;
            while (file_link.find_in_line(text[pos..])) |r| {
                const slice = text[pos + r.start .. pos + r.end];
                pos += r.end;
                const link = file_link.parse(slice) catch continue;
                const f = switch (link) {
                    .file => |f| f,
                    .dir, .url => continue,
                };
                if (tui.probed(f.path)) |_| continue;
                const path = self.allocator.dupe(u8, f.path) catch continue;
                unknown.append(self.allocator, path) catch self.allocator.free(path);
            }
        }
        if (unknown.items.len == 0) return false;
        tui.probe_all(unknown.items, .{ .bytes = tp.message.fmt(.{ "cmd", "open_file_links", .{"probed"} }).buf });
        return true;
    }

    pub fn copy_file_name(self: *Self, ctx: Context) Result {
        var mode: enum { all, file_name_only } = .all;
        _ = ctx.args.match(.{tp.extract(&mode)}) catch false;
        tui.clipboard().start_group();
        switch (mode) {
            .file_name_only => try self.copy_cursel_file_name(),
            .all => try self.copy_cursels_file_name_and_location(),
        }
        return tui.clipboard_send_to_system();
    }
    pub const copy_file_name_meta: Meta = .{
        .description = "Copy file name and location",
    };

    pub fn copy_internal_vim(self: *Self, _: Context) Result {
        const root = self.buf_root() catch return;
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel|
            clipboard.add_chunk(try copy_selection(root, sel, clipboard.allocator, self.metrics));
    }
    pub const copy_internal_vim_meta: Meta = .{ .description = "Copy selection to internal clipboard (vim)" };

    pub fn copy_line_internal_vim(self: *Self, _: Context) Result {
        const primary = self.get_primary();
        const root = self.buf_root() catch return;
        if (primary.selection) |_| {} else {
            const sel = primary.enable_selection(root, self.metrics);
            try move_cursor_begin(root, &sel.begin, self.metrics);
            try move_cursor_end(root, &sel.end, self.metrics);
            try move_cursor_right(root, &sel.end, self.metrics);
        }
        const clipboard = tui.clipboard();
        clipboard.start_group();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| if (cursel.selection) |sel|
            clipboard.add_chunk(try copy_selection(root, sel, clipboard.allocator, self.metrics));
    }
    pub const copy_line_internal_vim_meta: Meta = .{ .description = "Copy line to internal clipboard (vim)" };

    pub fn paste(self: *Self, ctx: Context) Result {
        var group_idx: usize = 0;
        var text_: []const u8 = &.{};
        const clipboard = tui.clipboard();
        const clipboard_entries: []const tui.Clipboard.Entry = if (try ctx.args.match(.{tp.extract(&group_idx)})) blk: {
            self.logger.print("paste: pasting group {d}", .{group_idx});
            break :blk clipboard.get_group(group_idx);
        } else if (try ctx.args.match(.{tp.extract(&text_)}))
            &[_]tui.Clipboard.Entry{.{ .text = text_ }}
        else
            clipboard.get_group(0);

        const b = try self.buf_for_update();
        var root = b.root;
        var bytes: usize = 0;

        if (clipboard_entries.len == 0) {
            self.logger.print("paste: nothing to paste", .{});
            return;
        }

        if (clipboard_entries.len > 1 and self.cursels.items.len == 1) {
            const cursel = self.get_primary();
            for (clipboard_entries) |item| {
                root = try self.insert(root, cursel, item.text, b.allocator);
                if (item.text[item.text.len - 1] != '\n')
                    root = try self.insert(root, cursel, "\n", b.allocator);
            }
        } else {
            var cursel_idx = self.cursels.items.len - 1;
            var idx = clipboard_entries.len - 1;
            while (true) {
                const cursel_ = &self.cursels.items[cursel_idx];
                if (cursel_.*) |*cursel| {
                    const text = clipboard_entries[idx].text;
                    root = try self.insert(root, cursel, text, b.allocator);
                    idx = if (idx == 0) clipboard_entries.len - 1 else idx - 1;
                    bytes += text.len;
                }
                if (cursel_idx == 0) break;
                cursel_idx -= 1;
            }
        }

        self.logger.print("paste: {d} bytes", .{bytes});

        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
        self.need_render();
    }
    pub const paste_meta: Meta = .{ .description = "Paste from internal clipboard", .arguments = &.{.integer} };

    pub fn paste_internal_vim(self: *Self, ctx: Context) Result {
        var text_: []const u8 = undefined;
        const clipboard_entries: []const tui.Clipboard.Entry = if (ctx.args.buf.len > 0 and try ctx.args.match(.{tp.extract(&text_)}))
            &[_]tui.Clipboard.Entry{.{ .text = text_ }}
        else
            tui.clipboard().get_group(0);

        if (clipboard_entries.len == 0) {
            self.logger.print("paste: nothing to paste", .{});
            return;
        }

        const b = try self.buf_for_update();
        var root = b.root;

        var bytes: usize = 0;
        var cursel_idx = self.cursels.items.len - 1;
        var idx = clipboard_entries.len - 1;
        while (true) {
            const cursel_ = &self.cursels.items[cursel_idx];
            if (cursel_.*) |*cursel| {
                const text = clipboard_entries[idx].text;
                root = try self.insert_line_vim(root, cursel, text, b.allocator);
                idx = if (idx == 0) clipboard_entries.len - 1 else idx - 1;
                bytes += text.len;
            }
            if (cursel_idx == 0) break;
            cursel_idx -= 1;
        }
        self.logger.print("paste: {d} bytes", .{bytes});

        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
        self.need_render();
    }
    pub const paste_internal_vim_meta: Meta = .{ .description = "Paste from internal clipboard (vim)" };

    pub fn delete_forward(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_right, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_forward_meta: Meta = .{ .description = "Delete next character" };

    pub fn cut_forward_internal(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_right, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_forward_internal_meta: Meta = .{ .description = "Cut next character to internal clipboard" };

    pub fn delete_backward(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_left, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_backward_meta: Meta = .{ .description = "Delete previous character" };

    pub fn smart_delete_backward(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var all_stop = true;
        var root = b.root;

        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |_| {
                // just delete selection
                root = self.delete_selection(root, cursel, b.allocator) catch continue;
                all_stop = false;
                continue;
            }

            // detect indentation
            const first = find_first_non_ws(root, cursel.cursor.row, self.metrics);

            // select char to the left
            with_selection_const(root, move_cursor_left, cursel, self.metrics) catch continue;

            // if we don't have a selection after move_cursor_left there is nothing to delete
            if (cursel.selection) |*sel| {
                if (first > sel.end.col) {
                    // we are inside leading whitespace
                    // select to next indentation boundary
                    while (sel.end.col > 0 and sel.end.col % self.indent_size != 0)
                        with_selection_const(root, move_cursor_left, cursel, self.metrics) catch break;
                } else {
                    // char being deleted
                    const egc_left, _, _ = sel.end.egc_at(root, self.metrics) catch {
                        root = self.delete_selection(root, cursel, b.allocator) catch continue;
                        all_stop = false;
                        continue;
                    };
                    // char to the right of char being deleted
                    const egc_right, _, _ = sel.begin.egc_at(root, self.metrics) catch {
                        root = self.delete_selection(root, cursel, b.allocator) catch continue;
                        all_stop = false;
                        continue;
                    };

                    // if left char is a smart pair left char, also delete smart pair right char
                    for (Buffer.unicode.char_pairs) |pair| if (std.mem.eql(u8, egc_left, pair[0]) and std.mem.eql(u8, egc_right, pair[1])) {
                        sel.begin.move_right(root, self.metrics) catch {};
                        break;
                    };
                }
            }
            root = self.delete_selection(root, cursel, b.allocator) catch continue;
            all_stop = false;
        };

        if (all_stop)
            return error.Stop;

        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_delete_backward_meta: Meta = .{ .description = "Delete previous character (smart)" };

    pub fn delete_word_left(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_word_left_space, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_word_left_meta: Meta = .{ .description = "Delete previous word" };

    pub fn cut_buffer_end(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_buffer_end, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_buffer_end_meta: Meta = .{ .description = "Cut to the end of the buffer (copies cut text into clipboard)" };

    pub fn cut_buffer_begin(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_buffer_begin, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_buffer_begin_meta: Meta = .{ .description = "Cut to the beginning of the buffer (copies cut text into clipboard)" };

    pub fn cut_word_left_vim(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_word_left_vim, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_word_left_vim_meta: Meta = .{ .description = "Cut previous word to internal clipboard (vim)" };

    pub fn delete_word_right(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_word_right_space, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_word_right_meta: Meta = .{ .description = "Delete next word" };

    pub fn cut_word_right_vim(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_word_right_vim, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_word_right_vim_meta: Meta = .{ .description = "Cut next word to internal clipboard (vim)" };

    pub fn delete_to_begin(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_begin, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_to_begin_meta: Meta = .{ .description = "Delete to beginning of line" };

    pub fn delete_to_end(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.delete_to(move_cursor_end, b.root, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_to_end_meta: Meta = .{ .description = "Delete to end of line" };

    pub fn select_line(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                if (cursel.selection) |*sel| {
                    sel.normalize();
                    move_cursor_begin(root, &sel.begin, self.metrics) catch {};
                    move_cursor_end(root, &sel.end, self.metrics) catch {};
                    blk: {
                        cursel.cursor.move_down(root, self.metrics) catch |e| switch (e) {
                            error.Stop => {
                                cursel.cursor.move_end(root, self.metrics);
                                break :blk;
                            },
                        };
                        move_cursor_begin(root, &cursel.cursor, self.metrics) catch {};
                    }
                    sel.end = cursel.cursor;
                } else {
                    self.select_line_at_cursor(root, cursel, .include_eol) catch {};
                }
            };
            self.collapse_cursors();
        }
    }
    pub const select_line_meta: Meta = .{ .description = "Select current line", .arguments = &.{.integer} };

    pub fn delete_line(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                const col = cursel.cursor.col;
                const target = cursel.cursor.target;
                try self.select_line_at_cursor(root, cursel, .include_eol);
                root = try self.delete_selection(root, cursel, b.allocator);
                cursel.cursor.col = col;
                cursel.cursor.target = target;
                cursel.cursor.clamp_to_buffer(root, self.metrics);
            };
        }
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const delete_line_meta: Meta = .{ .description = "Delete current line", .arguments = &.{.integer} };

    pub fn cut_to_end_vim(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.cut_to(move_cursor_end_vim, b.root);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const cut_to_end_vim_meta: Meta = .{ .description = "Cut to end of line (vim)" };

    pub fn join_next_line(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        try self.with_cursors_const_repeat(b.root, move_cursor_end, ctx);
        var root = try self.delete_to(move_cursor_right_until_non_whitespace, b.root, b.allocator);
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = try self.insert(root, cursel, " ", b.allocator);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const join_next_line_meta: Meta = .{ .description = "Join next line", .arguments = &.{.integer} };

    fn move_cursors_or_collapse_selection(
        self: *Self,
        direction: enum { left, right },
        ctx: Context,
    ) error{Stop}!void {
        const root = try self.buf_root();
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
                if (cursel.selection) |*sel| {
                    cursel.cursor = switch (direction) {
                        .left => if (sel.is_reversed()) sel.end else sel.begin,
                        .right => if (sel.is_reversed()) sel.begin else sel.end,
                    };
                    cursel.disable_selection(root, self.metrics);
                } else {
                    try with_cursor_const(root, switch (direction) {
                        .left => move_cursor_left,
                        .right => move_cursor_right,
                    }, cursel, self.metrics);
                }
            };
            self.collapse_cursors();
        }
        self.clamp(ctx.now);
    }

    pub fn move_left(self: *Self, ctx: Context) Result {
        self.move_cursors_or_collapse_selection(.left, ctx) catch {};
    }
    pub const move_left_meta: Meta = .{ .description = "Move cursor left", .arguments = &.{.integer} };

    pub fn move_right(self: *Self, ctx: Context) Result {
        self.move_cursors_or_collapse_selection(.right, ctx) catch {};
    }
    pub const move_right_meta: Meta = .{ .description = "Move cursor right", .arguments = &.{.integer} };

    fn move_cursor_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        move_cursor_left_unless(root, cursor, is_eol_left, metrics);
    }

    fn move_cursor_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        move_cursor_right_unless(root, cursor, is_eol_right_vim, metrics);
    }

    pub fn move_left_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_left_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_left_vim_meta: Meta = .{ .description = "Move cursor left (vim)", .arguments = &.{.integer} };

    pub fn move_right_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_right_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_right_vim_meta: Meta = .{ .description = "Move cursor right (vim)", .arguments = &.{.integer} };

    fn move_cursor_word_begin(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        if (is_non_word_char_at_cursor(root, cursor, metrics)) {
            move_cursor_left_until(root, cursor, is_word_boundary_right, metrics);
            try move_cursor_right(root, cursor, metrics);
        } else {
            move_cursor_left_until(root, cursor, is_word_boundary_left, metrics);
        }
    }

    fn move_cursor_word_end(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        if (is_non_word_char_at_cursor(root, cursor, metrics)) {
            move_cursor_right_until(root, cursor, is_word_boundary_left, metrics);
            try move_cursor_left(root, cursor, metrics);
        } else {
            move_cursor_right_until(root, cursor, is_word_boundary_right, metrics);
        }
        try move_cursor_right(root, cursor, metrics);
    }

    pub fn move_cursor_word_left(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        if (cursor.col == 0) {
            cursor.move_up(root, metrics) catch return;
            cursor.move_end(root, metrics);
            return;
        }
        try move_cursor_left(root, cursor, metrics);
        move_cursor_left_until(root, cursor, is_word_boundary_left, metrics);
    }

    pub fn move_cursor_word_left_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        try move_cursor_left(root, cursor, metrics);
        move_cursor_left_until(root, cursor, is_word_boundary_left_vim, metrics);
    }

    fn move_cursor_word_left_space(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        if (is_eol_left(root, cursor, metrics)) {
            try move_cursor_left(root, cursor, metrics);
            return;
        }
        try move_cursor_left(root, cursor, metrics);
        var next = cursor.*;
        next.move_left(root, metrics) catch
            return move_cursor_left_until(root, cursor, is_word_boundary_left, metrics);
        if (is_non_word_char_at_cursor(root, cursor, metrics) and is_non_word_char_at_cursor(root, &next, metrics))
            move_cursor_left_until(root, cursor, is_non_word_boundary_left, metrics)
        else
            move_cursor_left_until(root, cursor, is_word_boundary_left, metrics);
    }

    pub fn move_cursor_word_right(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        const line_width = root.line_width(cursor.row, metrics) catch 0;
        if (cursor.col >= line_width) {
            cursor.move_down(root, metrics) catch return;
            cursor.move_begin();
            return;
        }
        move_cursor_right_until(root, cursor, is_word_boundary_right, metrics);
        const new_line_width = root.line_width(cursor.row, metrics) catch 0;
        if (cursor.col >= new_line_width) return;
        try move_cursor_right(root, cursor, metrics);
    }

    pub fn move_cursor_word_right_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        try move_cursor_right(root, cursor, metrics);
        move_cursor_right_until(root, cursor, is_word_boundary_left_vim, metrics);
    }

    pub fn move_cursor_word_right_end_vim(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        try move_cursor_right(root, cursor, metrics);
        move_cursor_right_until(root, cursor, is_word_boundary_right_vim, metrics);
    }

    pub fn move_cursor_word_right_space(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        const line_width = root.line_width(cursor.row, metrics) catch 0;
        if (cursor.col >= line_width) {
            cursor.move_down(root, metrics) catch return;
            cursor.move_begin();
            return;
        }
        var next = cursor.*;
        next.move_right(root, metrics) catch {
            return;
        };
        if (is_non_word_char_at_cursor(root, cursor, metrics) and is_non_word_char_at_cursor(root, &next, metrics))
            move_cursor_right_until(root, cursor, is_non_word_boundary_right, metrics)
        else
            move_cursor_right_until(root, cursor, is_word_boundary_right, metrics);
        const new_line_width = root.line_width(cursor.row, metrics) catch 0;
        if (cursor.col >= new_line_width) return;
        try move_cursor_right(root, cursor, metrics);
    }

    pub fn move_cursor_right_until_non_whitespace(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) error{Stop}!void {
        move_cursor_right_until(root, cursor, is_non_whitespace_or_eol_at_cursor, metrics);
    }

    pub fn move_word_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_word_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_word_left_meta: Meta = .{ .description = "Move cursor left by word", .arguments = &.{.integer} };

    pub fn move_word_left_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_word_left_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_word_left_vim_meta: Meta = .{ .description = "Move cursor left by word (vim)", .arguments = &.{.integer} };

    pub fn move_word_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_word_right, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_word_right_meta: Meta = .{ .description = "Move cursor right by word", .arguments = &.{.integer} };

    pub fn move_word_right_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_word_right_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_word_right_vim_meta: Meta = .{ .description = "Move cursor right by word (vim)", .arguments = &.{.integer} };

    pub fn move_word_right_end_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_word_right_end_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_word_right_end_vim_meta: Meta = .{ .description = "Move cursor right by end of word (vim)", .arguments = &.{.integer} };

    fn move_cursor_to_line(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var line: usize = 0;
        if (!(ctx.args.match(.{tp.extract(&line)}) catch return error.Stop))
            return error.Stop;
        try cursor.move_to(root, line -| 1, cursor.col, metrics);
    }

    fn move_cursor_to_line_vim(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var line: usize = 0;
        _ = ctx.args.match(.{tp.extract(&line)}) catch false;
        try cursor.move_to(root, line -| 1, cursor.col, metrics);
    }

    fn move_cursor_to_char_left(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var egc: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
            return error.Stop;
        try move_cursor_left(root, cursor, metrics);
        while (true) {
            const curr_egc, _, _ = root.egc_at(cursor.row, cursor.col, metrics) catch return error.Stop;
            if (std.mem.eql(u8, curr_egc, egc))
                return;
            if (is_eol_left(root, cursor, metrics))
                return;
            move_cursor_left(root, cursor, metrics) catch return error.Stop;
        }
    }

    pub fn move_cursor_to_char_right(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var egc: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
            return error.Stop;
        try move_cursor_right(root, cursor, metrics);
        while (true) {
            const curr_egc, _, _ = root.egc_at(cursor.row, cursor.col, metrics) catch return error.Stop;
            if (std.mem.eql(u8, curr_egc, egc))
                return;
            if (is_eol_right(root, cursor, metrics))
                return;
            move_cursor_right(root, cursor, metrics) catch return error.Stop;
        }
    }

    fn move_cursor_till_char_left(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var egc: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
            return error.Stop;
        try move_cursor_left(root, cursor, metrics);
        var prev = cursor.*;
        try move_cursor_left(root, &prev, metrics);
        while (true) {
            const prev_egc, _, _ = root.egc_at(prev.row, prev.col, metrics) catch return error.Stop;
            if (std.mem.eql(u8, prev_egc, egc))
                return;
            if (is_eol_left(root, cursor, metrics))
                return;
            move_cursor_left(root, cursor, metrics) catch return error.Stop;
            move_cursor_left(root, &prev, metrics) catch return error.Stop;
        }
    }

    pub fn move_cursor_till_char_right(root: Buffer.Root, cursor: *Cursor, ctx: Context, metrics: Buffer.Metrics) error{Stop}!void {
        var egc: []const u8 = undefined;
        if (!(ctx.args.match(.{tp.extract(&egc)}) catch return error.Stop))
            return error.Stop;
        try move_cursor_right(root, cursor, metrics);
        var next = cursor.*;
        try move_cursor_right(root, &next, metrics);
        while (true) {
            const next_egc, _, _ = root.egc_at(next.row, next.col, metrics) catch return error.Stop;
            if (std.mem.eql(u8, next_egc, egc))
                return;
            if (is_eol_right(root, cursor, metrics))
                return;
            move_cursor_right(root, cursor, metrics) catch return error.Stop;
            move_cursor_right(root, &next, metrics) catch return error.Stop;
        }
    }

    pub fn move_to_char_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_arg(root, move_cursor_to_char_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_to_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_to_char_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_arg(root, move_cursor_to_char_right, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_to_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_till_char_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_arg(root, move_cursor_till_char_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_till_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_till_char_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_arg(root, move_cursor_till_char_right, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_till_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_or_select_to_char_left(self: *Self, ctx: Context) Result {
        const selected = if (self.get_primary().selection) |_| true else false;
        if (selected) try self.select_to_char_left(ctx) else try self.move_to_char_left(ctx);
    }
    pub const move_or_select_to_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn match_bracket(root: Buffer.Root, original_cursor: Cursor, metrics: Buffer.Metrics) error{Stop}!struct { usize, usize } {
        // Find match bracket fallback when tree-sitter is not available
        // Operates exclusively when opening and closing brackets are distinct, when no match is found returns error.Stop
        // on success row, col.
        var cursor = original_cursor;
        const bracket_egc, _, _ = root.egc_at(cursor.row, cursor.col, metrics) catch {
            return error.Stop;
        };
        var was_pair = false;
        var is_right_pair = false;
        var moving_cursor: *Cursor = &cursor;
        var move: enum { left, right } = .right;
        var current = bracket_egc;
        var closing = bracket_egc;
        for (Buffer.unicode.open_close_pairs) |pair| if (std.mem.eql(u8, bracket_egc, pair[0]) or std.mem.eql(u8, bracket_egc, pair[1])) {
            was_pair = true;
            is_right_pair = std.mem.eql(u8, bracket_egc, pair[1]);
            if (is_right_pair) {
                current = pair[1];
                closing = pair[0];
                move = .left;
            } else {
                current = pair[0];
                closing = pair[1];
            }
            break;
        };
        if (!was_pair) {
            return error.Stop;
        }
        var i: usize = 0;
        var balanced: u8 = 0;
        while (i < bracket_search_radius) : (i += 1) {
            switch (move) {
                .left => try moving_cursor.move_left(root, metrics),
                .right => try moving_cursor.move_right(root, metrics),
            }
            const curr_egc, _, _ = root.egc_at(moving_cursor.row, moving_cursor.col, metrics) catch {
                return error.Stop;
            };
            if (std.mem.eql(u8, current, curr_egc)) {
                balanced += 1;
            } else if (std.mem.eql(u8, closing, curr_egc)) {
                if (balanced == 0) {
                    return .{ moving_cursor.row, moving_cursor.col };
                }
                balanced = balanced - 1;
            }
        }
        return error.Stop;
    }

    fn move_to_match_bracket(root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) error{Stop}!void {
        const row, const col = try match_bracket(root, cursel.*.cursor, metrics);
        cursel.*.cursor.row = row;
        cursel.*.cursor.col = col;
    }

    pub fn goto_bracket(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_cursels_const(root, &move_to_match_bracket, self.metrics);
        self.clamp(ctx.now);
    }
    pub const goto_bracket_meta: Meta = .{ .description = "Go to matching bracket" };

    const QuoteRole = enum { opening, closing };

    fn row_start_cursor(root: Buffer.Root, cursor: Cursor, metrics: Buffer.Metrics) Cursor {
        var c = cursor;

        while (true) {
            var prev = c;
            prev.move_left(root, metrics) catch break;
            if (prev.row != c.row) break;
            c = prev;
        }

        return c;
    }

    fn quote_is_escaped(root: Buffer.Root, quote_cursor: Cursor, metrics: Buffer.Metrics) bool {
        var cursor = quote_cursor;
        var backslashes: usize = 0;

        while (true) {
            var prev = cursor;
            prev.move_left(root, metrics) catch break;
            if (prev.row != cursor.row) break;

            const egc, _, _ = root.egc_at(prev.row, prev.col, metrics) catch break;
            if (!std.mem.eql(u8, egc, "\\")) break;

            backslashes += 1;
            cursor = prev;
        }

        return (backslashes % 2) == 1;
    }

    fn find_unescaped_quote(
        root: Buffer.Root,
        start: Cursor,
        metrics: Buffer.Metrics,
        direction: enum { left, right },
        quote: []const u8,
    ) error{Stop}!Cursor {
        var cursor = start;
        var i: usize = 0;

        while (i < bracket_search_radius) : (i += 1) {
            switch (direction) {
                .left => cursor.move_left(root, metrics) catch return error.Stop,
                .right => cursor.move_right(root, metrics) catch return error.Stop,
            }

            const egc, _, _ = root.egc_at(cursor.row, cursor.col, metrics) catch {
                return error.Stop;
            };

            if (!std.mem.eql(u8, egc, quote)) continue;
            if (quote_is_escaped(root, cursor, metrics)) continue;

            return cursor;
        }

        return error.Stop;
    }

    fn quote_role_on_row(
        root: Buffer.Root,
        quote_cursor: Cursor,
        metrics: Buffer.Metrics,
        quote: []const u8,
    ) error{Stop}!QuoteRole {
        var cursor = row_start_cursor(root, .{ .row = quote_cursor.row, .col = 0 }, metrics);
        var opening = true;

        while (cursor.row == quote_cursor.row and cursor.col <= quote_cursor.col) {
            const egc, _, _ = root.egc_at(cursor.row, cursor.col, metrics) catch {
                return error.Stop;
            };

            if (std.mem.eql(u8, egc, quote) and !quote_is_escaped(root, cursor, metrics)) {
                if (cursor.col == quote_cursor.col) {
                    return if (opening) .opening else .closing;
                }
                opening = !opening;
            }

            cursor.move_right(root, metrics) catch break;
        }

        return error.Stop;
    }

    pub fn find_quote_pair(
        root: Buffer.Root,
        original_cursor: Cursor,
        metrics: Buffer.Metrics,
        quote: []const u8,
    ) error{Stop}!struct { struct { usize, usize }, struct { usize, usize } } {

        // If the cursor is already on a quote, use it directly as the anchor.
        // Otherwise find the nearest quote, preferring rightward.
        const cursor_egc, _, _ = root.egc_at(original_cursor.row, original_cursor.col, metrics) catch return error.Stop;
        const anchor = if (std.mem.eql(u8, cursor_egc, quote))
            original_cursor
        else
            find_unescaped_quote(root, original_cursor, metrics, .right, quote) catch
                find_unescaped_quote(root, original_cursor, metrics, .left, quote) catch
                return error.Stop;

        const role = try quote_role_on_row(root, anchor, metrics, quote);

        const other = switch (role) {
            .opening => try find_unescaped_quote(root, anchor, metrics, .right, quote),
            .closing => try find_unescaped_quote(root, anchor, metrics, .left, quote),
        };

        return switch (role) {
            .opening => .{
                .{ anchor.row, anchor.col },
                .{ other.row, other.col },
            },
            .closing => .{
                .{ other.row, other.col },
                .{ anchor.row, anchor.col },
            },
        };
    }

    pub fn move_or_select_to_char_right(self: *Self, ctx: Context) Result {
        const selected = if (self.get_primary().selection) |_| true else false;
        if (selected) try self.select_to_char_right(ctx) else try self.move_to_char_right(ctx);
    }
    pub const move_or_select_to_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn move_up(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_up, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_up_meta: Meta = .{ .description = "Move cursor up", .arguments = &.{.integer} };

    pub fn move_up_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_up_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_up_vim_meta: Meta = .{ .description = "Move cursor up (vim)", .arguments = &.{.integer} };

    pub fn add_cursor_up(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            try self.push_cursor();
            const primary = self.get_primary();
            move_cursor_up(root, &primary.cursor, self.metrics) catch {};
        }
        self.collapse_cursors();
        self.clamp(ctx.now);
    }
    pub const add_cursor_up_meta: Meta = .{ .description = "Add cursor up", .arguments = &.{.integer} };

    pub fn move_down(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_down, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_down_meta: Meta = .{ .description = "Move cursor down", .arguments = &.{.integer} };

    pub fn move_down_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_down_vim, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_down_vim_meta: Meta = .{ .description = "Move cursor down (vim)", .arguments = &.{.integer} };

    pub fn add_cursor_down(self: *Self, ctx: Context) Result {
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            try self.push_cursor();
            const primary = self.get_primary();
            const root = try self.buf_root();
            move_cursor_down(root, &primary.cursor, self.metrics) catch {};
        }
        self.collapse_cursors();
        self.clamp(ctx.now);
    }
    pub const add_cursor_down_meta: Meta = .{ .description = "Add cursor down", .arguments = &.{.integer} };

    pub fn add_cursor_next_match(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            if (self.matches.items.len == 0) {
                const root = self.buf_root() catch return;
                self.with_cursors_const_once(root, move_cursor_word_begin) catch {};
                try self.with_selections_const_once(root, move_cursor_word_end);
            } else if (self.get_next_match(self.get_primary().cursor)) |match| {
                if (self.get_primary().selection) |_|
                    try self.push_cursor();
                const primary = self.get_primary();
                const root = self.buf_root() catch return;
                primary.selection = match.to_selection();
                match.has_selection = true;
                primary.cursor.move_to(root, match.end.row, match.end.col, self.metrics) catch return;
            }
        }
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const add_cursor_next_match_meta: Meta = .{ .description = "Add cursor at next highlighted match", .arguments = &.{.integer} };

    pub fn add_cursor_prev_match(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var repeat: usize = 1;
        _ = ctx.args.match(.{tp.extract(&repeat)}) catch false;
        while (repeat > 0) : (repeat -= 1) {
            if (self.matches.items.len == 0) {
                const root = self.buf_root() catch return;
                self.with_cursors_const_once(root, move_cursor_word_begin) catch {};
                try self.with_selections_const_once(root, move_cursor_word_end);
            } else if (self.get_prev_match(self.get_primary().cursor)) |match| {
                if (self.get_primary().selection) |_|
                    try self.push_cursor();
                const primary = self.get_primary();
                const root = self.buf_root() catch return;
                primary.selection = match.to_selection();
                match.has_selection = true;
                primary.cursor.move_to(root, match.end.row, match.end.col, self.metrics) catch return;
            }
        }
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const add_cursor_prev_match_meta: Meta = .{ .description = "Add cursor at previous highlighted match", .arguments = &.{.integer} };

    pub fn add_cursor_all_matches(self: *Self, ctx: Context) Result {
        if (self.matches.items.len == 0) return;
        try self.send_editor_jump_source();
        const primary_cursor = self.get_primary().cursor;
        while (self.get_next_match(self.get_primary().cursor)) |match| {
            if (self.get_primary().selection) |_|
                try self.push_cursor();
            const primary = self.get_primary();
            const root = self.buf_root() catch return;
            primary.selection = match.to_selection();
            match.has_selection = true;
            primary.cursor.move_to(root, match.end.row, match.end.col, self.metrics) catch return;
        }
        self.set_primary_selection_from_cursor(primary_cursor) catch @panic("OOM add_cursor_all_matches");
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const add_cursor_all_matches_meta: Meta = .{ .description = "Add cursors to all highlighted matches" };

    fn add_cursors_to_cursel_line_ends(self: *Self, root: Buffer.Root, cursel: *CurSel) !void {
        const sel = cursel.enable_selection(root, self.metrics);
        sel.normalize();
        var row = sel.begin.row;
        while (row <= sel.end.row) : (row += 1) {
            const new_cursel = try self.cursels.addOne(self.allocator);
            new_cursel.* = CurSel{
                .selection = null,
                .cursor = .{
                    .row = row,
                    .col = 0,
                },
            };
            new_cursel.*.?.cursor.move_end(root, self.metrics);
        }
    }

    pub fn add_cursors_to_line_ends(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        const cursels = try self.cursels.toOwnedSlice(self.allocator);
        defer self.allocator.free(cursels);
        for (cursels) |*cursel_| if (cursel_.*) |*cursel|
            try self.add_cursors_to_cursel_line_ends(root, cursel);
        self.collapse_cursors();
        self.clamp(ctx.now);
    }
    pub const add_cursors_to_line_ends_meta: Meta = .{ .description = "Add cursors to all lines in selection" };

    fn pull_cursel_up(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        const saved = cursel.*;
        errdefer cursel.* = saved;
        const sel = cursel.expand_selection_to_line(root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const cut_text_raw = copy_selection(root, sel.*, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(cut_text_raw);

        const is_last_no_nl = sel.end.col != 0;

        var cut_text_buf: ?[]u8 = null;
        defer if (cut_text_buf) |t| sfa_allocator.free(t);
        const cut_text: []const u8 = if (is_last_no_nl) blk: {
            const buf = sfa_allocator.alloc(u8, cut_text_raw.len + 1) catch return error.Stop;
            cut_text_buf = buf;
            @memcpy(buf[0..cut_text_raw.len], cut_text_raw);
            buf[cut_text_raw.len] = '\n';
            break :blk buf;
        } else cut_text_raw;

        root = try self.delete_selection(root, cursel, allocator);
        try cursel.cursor.move_up(root, self.metrics);
        root = self.insert(root, cursel, cut_text, allocator) catch return error.Stop;
        cursel.* = saved;
        try cursel.cursor.move_up(root, self.metrics);
        if (cursel.selection) |*sel_| {
            try sel_.begin.move_up(root, self.metrics);
            try sel_.end.move_up(root, self.metrics);
        }

        if (is_last_no_nl) {
            const last_content_row = root.lines() - 2;
            var del_begin: Cursor = .{ .row = last_content_row, .col = 0 };
            del_begin.move_end(root, self.metrics);
            var tmp: CurSel = .{
                .cursor = del_begin,
                .selection = .{ .begin = del_begin, .end = .{ .row = last_content_row + 1, .col = 0 } },
            };
            root = try self.delete_selection(root, &tmp, allocator);
        }
        return root;
    }

    pub fn pull_up(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat_by_row(b.root, pull_cursel_up, b.allocator, ctx, .asc);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const pull_up_meta: Meta = .{ .description = "Pull line up", .arguments = &.{.integer} };

    fn pull_cursel_down(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        const saved = cursel.*;
        errdefer cursel.* = saved;
        const cursor_row_before = cursel.cursor.row;
        const lines_before = root.lines();
        const sel = cursel.expand_selection_to_line(root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const cut_text = if (sel.empty())
            &.{}
        else
            copy_selection(root, sel.*, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(cut_text);
        root = try self.delete_selection(root, cursel, allocator);
        const moved_down = blk: {
            cursel.cursor.move_down(root, self.metrics) catch break :blk false;
            break :blk true;
        };
        if (moved_down) {
            root = self.insert(root, cursel, cut_text, allocator) catch return error.Stop;
        } else {
            if (cursor_row_before >= lines_before - 1) return error.Stop;
            cursel.cursor.move_end(root, self.metrics);
            root = self.insert(root, cursel, "\n", allocator) catch return error.Stop;
            const cut_no_nl = if (std.mem.endsWith(u8, cut_text, "\n"))
                cut_text[0 .. cut_text.len - 1]
            else
                cut_text;
            if (cut_no_nl.len > 0)
                root = self.insert(root, cursel, cut_no_nl, allocator) catch return error.Stop;
        }
        cursel.* = saved;
        try cursel.cursor.move_down(root, self.metrics);
        if (cursel.selection) |*sel_| {
            try sel_.begin.move_down(root, self.metrics);
            try sel_.end.move_down(root, self.metrics);
        }
        return root;
    }

    pub fn pull_down(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat_by_row(b.root, pull_cursel_down, b.allocator, ctx, .desc);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const pull_down_meta: Meta = .{ .description = "Pull line down", .arguments = &.{.integer} };

    fn dupe_cursel_up(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        var sel: Selection = if (cursel.selection) |sel_| sel_ else Selection.line_from_cursor(cursel.cursor, root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const text = copy_selection(root, sel, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(text);

        cursel.cursor = sel.begin;
        var add_eol = false;
        if (cursel.selection) |_| {
            cursel.disable_selection(root, self.metrics);
        } else {
            var test_eof = sel.end;
            test_eof.move_right(root, self.metrics) catch { // test for EOF
                add_eol = true;
            };
        }
        root = self.insert(root, cursel, text, allocator) catch return error.Stop;
        if (add_eol) {
            root = self.insert(root, cursel, "\n", allocator) catch return error.Stop;
            sel.end.move_right(root, self.metrics) catch {};
        }
        cursel.selection = .{ .begin = sel.end, .end = sel.begin };
        cursel.cursor = sel.begin;
        return root;
    }

    pub fn dupe_up(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat(b.root, dupe_cursel_up, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const dupe_up_meta: Meta = .{ .description = "Duplicate line or selection up/backwards", .arguments = &.{.integer} };

    fn dupe_cursel_down(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        const sel: Selection = if (cursel.selection) |sel_| sel_ else Selection.line_from_cursor(cursel.cursor, root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const text = copy_selection(root, sel, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(text);

        cursel.cursor = sel.end;
        if (cursel.selection) |_| {
            cursel.disable_selection(root, self.metrics);
        } else {
            var test_eof = sel.end;
            test_eof.move_right(root, self.metrics) catch { // test for EOF
                root = self.insert(root, cursel, "\n", allocator) catch return error.Stop;
            };
        }
        root = self.insert(root, cursel, text, allocator) catch return error.Stop;
        cursel.selection = .{ .begin = sel.end, .end = cursel.cursor };
        return root;
    }

    pub fn dupe_down(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat(b.root, dupe_cursel_down, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const dupe_down_meta: Meta = .{ .description = "Duplicate line or selection down/forwards", .arguments = &.{.integer} };

    fn underline_cursel_with_char(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator, ctx: command.Context) error{Stop}!Buffer.Root {
        var symbol: []const u8 = undefined;
        var mode: enum { solid, space } = .space;
        if (!(ctx.args.match(.{tp.extract(&symbol)}) catch return error.Stop) and
            !(ctx.args.match(.{ tp.extract(&symbol), tp.extract(&mode) }) catch return error.Stop))
            return error.Stop;
        var root = root_;
        const sel: Selection = if (cursel.selection) |sel_| sel_ else Selection.line_from_cursor(cursel.cursor, root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const text = copy_selection(root, sel, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(text);

        var underlined: std.Io.Writer.Allocating = .init(sfa_allocator);
        defer underlined.deinit();

        var text_egcs = text;
        while (text_egcs.len > 0) {
            var colcount: usize = 1;
            const egc_len = self.metrics.egc_length(self.metrics, text_egcs, &colcount, 0);
            switch (text_egcs[0]) {
                '\t' => underlined.writer.writeAll("\t") catch {},
                '\n' => underlined.writer.writeAll(text_egcs[0..egc_len]) catch {},
                ' ' => underlined.writer.writeAll(switch (mode) {
                    .space => text_egcs[0..egc_len],
                    .solid => symbol,
                }) catch {},
                else => while (colcount > 0) : (colcount -= 1) underlined.writer.writeAll(symbol) catch {},
            }
            text_egcs = text_egcs[egc_len..];
        }

        cursel.cursor = sel.end;
        if (cursel.selection) |_| {
            cursel.disable_selection(root, self.metrics);
        } else {
            var test_eof = sel.end;
            test_eof.move_right(root, self.metrics) catch { // test for EOF
                root = self.insert(root, cursel, "\n", allocator) catch return error.Stop;
            };
        }
        root = self.insert(root, cursel, underlined.written(), allocator) catch return error.Stop;
        cursel.selection = .{ .begin = sel.end, .end = cursel.cursor };
        return root;
    }

    pub fn underline_with_char(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_once_arg(b.root, underline_cursel_with_char, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const underline_with_char_meta: Meta = .{ .arguments = &.{.string} };

    fn toggle_cursel_prefix(self: *Self, root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return self.toggle_cursel_prefix_impl(root, cursel, allocator, false);
    }

    fn toggle_cursel_prefix_blank(self: *Self, root: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return self.toggle_cursel_prefix_impl(root, cursel, allocator, true);
    }

    fn toggle_cursel_prefix_impl(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator, prefix_blank_lines: bool) error{Stop}!Buffer.Root {
        var root = root_;
        const saved = cursel.*;
        const sel = cursel.expand_selection_to_line(root, self.metrics);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const text = copy_selection(root, sel.*, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(text);
        const blank = blk: {
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| if (text_manip.find_first_non_ws(line) != null) break :blk false;
            break :blk true;
        };
        if (blank and !prefix_blank_lines) {
            cursel.* = saved;
            return root;
        }
        root = try self.delete_selection(root, cursel, allocator);
        const new_text = if (blank) blk: {
            const line_len = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
            break :blk std.mem.concat(sfa_allocator, u8, &.{ text[0..line_len], self.prefix, text[line_len..] }) catch return error.Stop;
        } else text_manip.toggle_prefix_in_text(self.prefix, text, sfa_allocator) catch return error.Stop;
        defer sfa_allocator.free(new_text);
        if (new_text.len > 0)
            root = self.insert(root, cursel, new_text, allocator) catch return error.Stop;
        cursel.* = saved;
        cursel.cursor.clamp_to_buffer(root, self.metrics);
        return root;
    }

    pub fn toggle_prefix(self: *Self, ctx: Context) Result {
        var prefix: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&prefix)}))
            return;
        @memcpy(self.prefix_buf[0..prefix.len], prefix);
        self.prefix = self.prefix_buf[0..prefix.len];
        const b = try self.buf_for_update();
        const operator: cursel_operator_mut = if (self.count_cursels() == 1) toggle_cursel_prefix_blank else toggle_cursel_prefix;
        const root = try self.with_cursels_mut_once(b.root, operator, b.allocator);
        try self.update_buf(root, ctx.now);
    }
    pub const toggle_prefix_meta: Meta = .{ .arguments = &.{.string} };

    pub fn toggle_comment(self: *Self, _: Context) Result {
        const comment = if (self.file_type) |file_type| file_type.comment else "#";
        return self.toggle_prefix(command.fmt(.{comment}));
    }
    pub const toggle_comment_meta: Meta = .{ .description = "Toggle comment" };

    fn indent_at_cursor(self: *Self, root: Buffer.Root, cursor: Cursor, allocator: Allocator) error{Stop}!Buffer.Root {
        const space = "                                ";
        var cursel: CurSel = .{};
        cursel.cursor = cursor;
        switch (self.indent_mode) {
            .spaces, .auto => {
                const cols = self.indent_size - cursor.col % self.indent_size;
                return self.insert(root, &cursel, space[0..cols], allocator) catch return error.Stop;
            },
            .tabs => {
                return self.insert(root, &cursel, "\t", allocator) catch return error.Stop;
            },
        }
    }

    fn indent_at_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        if (cursel.selection) |*sel_| {
            var root = root_;
            var sel = sel_.*;
            const sel_from_start = sel_.begin.col == 0;
            sel.normalize();
            while (sel.begin.row < sel.end.row) : (sel.begin.row += 1)
                root = try self.indent_cursor(root, sel.begin, true, allocator);
            if (sel.end.col > 0)
                root = try self.indent_cursor(root, sel.end, true, allocator);
            if (sel_from_start)
                sel_.begin.col = 0;
            return root;
        } else return try self.indent_at_cursor(root_, cursel.cursor, allocator);
    }

    pub fn indent_at(self: *Self, ctx: Context) Result {
        if (self.pop_tabstop()) return;
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat(b.root, indent_at_cursel, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
    }
    pub const indent_at_meta: Meta = .{ .description = "Add indentation at cursor (or pop tabstop)", .arguments = &.{.integer} };

    fn indent_cursor(self: *Self, root_: Buffer.Root, cursor: Cursor, no_blank_line: bool, allocator: Allocator) error{Stop}!Buffer.Root {
        const space = "                                ";
        var cursel: CurSel = .{};
        cursel.cursor = cursor;
        var root = root_;
        try move_cursor_begin(root, &cursel.cursor, self.metrics);
        if (no_blank_line and (root.line_width(cursel.cursor.row, self.metrics) catch 0 == 0))
            return root;
        switch (self.indent_mode) {
            .spaces, .auto => {
                root = try self.expand_tabs(root, cursel.cursor.row, allocator);
                const cols = self.indent_size - find_first_non_ws(root, cursel.cursor.row, self.metrics) % self.indent_size;
                return self.insert(root, &cursel, space[0..cols], allocator) catch return error.Stop;
            },
            .tabs => {
                return self.insert(root, &cursel, "\t", allocator) catch return error.Stop;
            },
        }
    }

    fn indent_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        if (cursel.selection) |*sel_| {
            var root = root_;
            var sel = sel_.*;
            const sel_from_start = sel_.begin.col == 0;
            sel.normalize();
            while (sel.begin.row < sel.end.row) : (sel.begin.row += 1)
                root = try self.indent_cursor(root, sel.begin, true, allocator);
            if (sel.end.col > 0)
                root = try self.indent_cursor(root, sel.end, true, allocator);
            if (sel_from_start)
                sel_.begin.col = 0;
            cursel.cursor.clamp_to_buffer(root, self.metrics);
            return root;
        } else {
            const root = try self.indent_cursor(root_, cursel.cursor, self.cursels.items.len > 1, allocator);
            cursel.cursor.clamp_to_buffer(root, self.metrics);
            return root;
        }
    }

    pub fn indent(self: *Self, ctx: Context) Result {
        if (self.pop_tabstop()) return;
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat(b.root, indent_cursel, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
    }
    pub const indent_meta: Meta = .{ .description = "Indent current line (or pop tabstop)", .arguments = &.{.integer} };

    pub fn indent_no_tabstop(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_repeat(b.root, indent_cursel, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
    }
    pub const indent_no_tabstop_meta: Meta = .{ .description = "Indent current line", .arguments = &.{.integer} };

    fn expand_tabs(self: *Self, root_: Buffer.Root, row: usize, allocator: Allocator) error{Stop}!Buffer.Root {
        var col: usize = 0;
        var root = root_;
        var tab_width = self.tab_width;
        while (true) {
            const cursor: Cursor = .{ .row = row, .col = col };
            const egc, _, _ = cursor.egc_at(root, self.metrics) catch return root;
            if (egc[0] == ' ') {
                col += 1;
                tab_width -= 1;
                if (tab_width == 0)
                    tab_width = self.tab_width;
                continue;
            }
            if (egc[0] != '\t') return root;

            var cursel: CurSel = .{
                .cursor = cursor,
                .selection = .{
                    .begin = cursor,
                    .end = .{ .row = row, .col = col + tab_width },
                },
            };
            const space = "                                ";
            root = self.insert(root, &cursel, space[0..tab_width], allocator) catch return root;
            col += tab_width;
            tab_width = self.tab_width;
        }
    }

    fn unindent_cursor(self: *Self, root_: Buffer.Root, cursor: *Cursor, cursor_protect: ?*Cursor, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        var cursel: CurSel = .{};
        cursel.cursor = cursor.*;
        const first = find_first_non_ws(root, cursel.cursor.row, self.metrics);
        if (first == 0) return root;
        const off = first % self.indent_size;
        const cols = if (off == 0) self.indent_size else off;
        const sel = cursel.enable_selection(root, self.metrics);
        try sel.begin.move_to(root, sel.begin.row, first, self.metrics);
        try sel.end.move_to(root, sel.end.row, first - cols, self.metrics);
        var saved = false;
        if (cursor_protect) |cp| if (cp.row == cursor.row and cp.col < first and cp.col >= first - cols) {
            cp.col = first + 1;
            saved = true;
        };
        if (self.indent_mode == .spaces)
            root = try self.expand_tabs(root, cursel.cursor.row, allocator);
        root = try self.delete_selection(root, &cursel, allocator);
        if (cursor_protect) |cp| if (saved) {
            try cp.move_to(root, cp.row, first - cols, self.metrics);
            cp.clamp_to_buffer(root, self.metrics);
        };
        return root;
    }

    fn unindent_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        if (cursel.selection) |sel_| {
            var root = root_;
            var sel = sel_;
            sel.normalize();
            while (sel.begin.row < sel.end.row) : (sel.begin.row += 1)
                root = try self.unindent_cursor(root, &sel.begin, &cursel.cursor, allocator);
            if (sel.end.col > 0)
                root = try self.unindent_cursor(root, &sel.end, &cursel.cursor, allocator);
            return root;
        } else return self.unindent_cursor(root_, &cursel.cursor, &cursel.cursor, allocator);
    }

    fn restore_cursels(self: *Self) void {
        self.cursels.clearAndFree(self.allocator);
        self.cursels = self.cursels_saved.clone(self.allocator) catch return;
    }

    pub fn unindent(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        errdefer self.restore_cursels();
        const previous_len = self.cursels.items.len;
        const root = try self.with_cursels_mut_repeat(b.root, unindent_cursel, b.allocator, ctx);
        if (self.cursels.items.len != previous_len)
            self.restore_cursels();
        try self.update_buf(root, ctx.now);
    }
    pub const unindent_meta: Meta = .{ .description = "Unindent current line", .arguments = &.{.integer} };

    pub fn scroll_up(self: *Self, ctx: Context) Result {
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        self.scroll_up_internal(count, ctx.now);
    }
    pub const scroll_up_meta: Meta = .{ .description = "Scroll up", .arguments = &.{.integer} };

    pub fn scroll_down(self: *Self, ctx: Context) Result {
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        self.scroll_down_internal(count, ctx.now);
    }
    pub const scroll_down_meta: Meta = .{ .description = "Scroll down", .arguments = &.{.integer} };

    pub fn move_scroll_up(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_up, ctx) catch {};
        self.view.move_up() catch {};
        self.clamp(ctx.now);
    }
    pub const move_scroll_up_meta: Meta = .{ .description = "Move and scroll up", .arguments = &.{.integer} };

    pub fn move_scroll_down(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_down, ctx) catch {};
        self.view.move_down(root) catch {};
        self.clamp(ctx.now);
    }
    pub const move_scroll_down_meta: Meta = .{ .description = "Move and scroll down", .arguments = &.{.integer} };

    pub fn scroll_left(self: *Self, ctx: Context) Result {
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        self.glide_cols(.left, count);
    }
    pub const scroll_left_meta: Meta = .{ .description = "Scroll left", .arguments = &.{.integer} };

    pub fn scroll_right(self: *Self, ctx: Context) Result {
        var count: usize = 1;
        _ = ctx.args.match(.{tp.extract(&count)}) catch false;
        self.glide_cols(.right, count);
    }
    pub const scroll_right_meta: Meta = .{ .description = "Scroll right", .arguments = &.{.integer} };

    pub fn mouse_scroll_left(self: *Self, actions: tui.MouseActions) void {
        const scroll_step_horizontal = tui.config().scroll_step_horizontal;
        const scroll_step_horizontal_fast = scroll_step_horizontal * 5;
        self.glide_cols(.left, if (actions.fast_scroll)
            scroll_step_horizontal_fast
        else
            scroll_step_horizontal);
    }

    pub fn mouse_scroll_right(self: *Self, actions: tui.MouseActions) void {
        const scroll_step_horizontal = tui.config().scroll_step_horizontal;
        const scroll_step_horizontal_fast = scroll_step_horizontal * 5;
        self.glide_cols(.right, if (actions.fast_scroll)
            scroll_step_horizontal_fast
        else
            scroll_step_horizontal);
    }

    pub fn move_scroll_page_up(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_page_up, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_page_up(ctx);
        }
    }
    pub const move_scroll_page_up_meta: Meta = .{ .description = "Move and scroll page up" };

    pub fn move_scroll_page_down(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_page_down, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_page_down(ctx);
        }
    }
    pub const move_scroll_page_down_meta: Meta = .{ .description = "Move and scroll page down" };

    pub fn move_scroll_half_page_up(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_half_page_up, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_half_page_up(ctx);
        }
    }
    pub const move_scroll_half_page_up_meta: Meta = .{ .description = "Move and scroll half a page up" };

    pub fn move_scroll_half_page_up_vim(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_half_page_up_vim, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_half_page_up(ctx);
        }
    }
    pub const move_scroll_half_page_up_vim_meta: Meta = .{ .description = "Move and scroll half a page up (vim)" };

    pub fn move_scroll_half_page_down(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_half_page_down, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_half_page_down(ctx);
        }
    }
    pub const move_scroll_half_page_down_meta: Meta = .{ .description = "Move and scroll half a page down" };

    pub fn move_scroll_half_page_down_vim(self: *Self, ctx: Context) Result {
        if (self.screen_cursor(&self.get_primary().cursor)) |cursor| {
            const root = try self.buf_root();
            self.with_cursors_and_view_const(root, move_cursor_half_page_down_vim, &self.view) catch {};
            const new_cursor_row = self.get_primary().cursor.row;
            self.update_scroll_dest_abs(if (cursor.row > new_cursor_row) 0 else new_cursor_row - cursor.row, ctx.now);
        } else {
            return self.move_half_page_down(ctx);
        }
    }
    pub const move_scroll_half_page_down_vim_meta: Meta = .{ .description = "Move and scroll half a page down (vim)" };

    pub fn smart_move_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_cursors_const_once(root, smart_move_cursor_begin);
        self.clamp(ctx.now);
    }
    pub const smart_move_begin_meta: Meta = .{ .description = "Move cursor to beginning of line (smart)" };

    pub fn move_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_cursors_const_once(root, move_cursor_begin);
        self.clamp(ctx.now);
    }
    pub const move_begin_meta: Meta = .{ .description = "Move cursor to beginning of line" };

    pub fn move_end(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_cursors_const_once(root, move_cursor_end);
        self.clamp(ctx.now);
    }
    pub const move_end_meta: Meta = .{ .description = "Move cursor to end of line" };

    pub fn move_page_up(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_cursors_and_view_const(root, move_cursor_page_up, &self.view);
        self.clamp(ctx.now);
    }
    pub const move_page_up_meta: Meta = .{ .description = "Move cursor page up" };

    pub fn move_page_down(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_cursors_and_view_const(root, move_cursor_page_down, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const move_page_down_meta: Meta = .{ .description = "Move cursor page down" };

    pub fn move_half_page_up(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_cursors_and_view_const(root, move_cursor_page_up, &self.view);
        self.clamp(ctx.now);
    }
    pub const move_half_page_up_meta: Meta = .{ .description = "Move cursor half a page up" };

    pub fn move_half_page_down(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_cursors_and_view_const(root, move_cursor_page_down, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const move_half_page_down_meta: Meta = .{ .description = "Move cursor half a page down" };

    pub fn move_buffer_begin(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        self.get_primary().cursor.move_buffer_begin();
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const move_buffer_begin_meta: Meta = .{ .description = "Move cursor to start of file" };

    pub fn move_buffer_end(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        const root = self.buf_root() catch return;
        self.get_primary().cursor.move_buffer_end(root, self.metrics);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const move_buffer_end_meta: Meta = .{ .description = "Move cursor to end of file" };

    fn move_cursor_to_next_empty_line(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        var seen_popd = false;
        while (true) {
            const line_width = root.line_width(cursor.row, metrics) catch return;
            if (line_width > 0)
                seen_popd = true
            else if (seen_popd)
                return;
            cursor.move_down(root, metrics) catch |e| switch (e) {
                error.Stop => {
                    cursor.move_end(root, metrics);
                    return;
                },
            };
        }
    }

    fn move_cursor_to_prev_empty_line(root: Buffer.Root, cursor: *Cursor, metrics: Buffer.Metrics) !void {
        var seen_popd = false;
        while (true) {
            const line_width = root.line_width(cursor.row, metrics) catch return;
            if (line_width > 0)
                seen_popd = true
            else if (seen_popd)
                return;
            cursor.move_up(root, metrics) catch |e| switch (e) {
                error.Stop => {
                    cursor.move_begin();
                    return;
                },
            };
        }
    }

    pub fn move_par_end(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_to_next_empty_line, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_par_end_meta: Meta = .{ .description = "Move to end of paragraph", .arguments = &.{.integer} };

    pub fn move_par_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_repeat(root, move_cursor_to_prev_empty_line, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const move_par_begin_meta: Meta = .{ .description = "Move to beginning of paragraph", .arguments = &.{.integer} };

    pub fn select_par_end(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_selections_const_repeat(root, move_cursor_to_next_empty_line, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_par_end_meta: Meta = .{ .description = "Select to end of paragraph", .arguments = &.{.integer} };

    pub fn select_par_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_selections_const_repeat(root, move_cursor_to_prev_empty_line, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_par_begin_meta: Meta = .{ .description = "Select to beginning of paragraph", .arguments = &.{.integer} };

    pub fn select_par(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_cursors_const_once(root, move_cursor_to_prev_empty_line) catch {};
        self.with_selections_const_repeat(root, move_cursor_to_next_empty_line, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_par_meta: Meta = .{ .description = "Select paragraph", .arguments = &.{.integer} };

    pub fn cancel(self: *Self, _: Context) Result {
        self.clear_info_box();
        self.file_link_highlight = null;
        self.cancel_all_tabstops();
        self.cancel_all_selections();
        self.cancel_all_matches();
        @import("keybind").clear_integer_argument();
    }
    pub const cancel_meta: Meta = .{ .description = "Cancel current action" };

    pub fn enable_selection(self: *Self, _: Context) Result {
        const root = try self.buf_root();
        _ = self.get_primary().enable_selection(root, self.metrics);
    }
    pub const enable_selection_meta: Meta = .{ .description = "Enable selection" };

    pub fn select_line_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.selection_mode = .line;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel|
            try self.select_line_at_cursor(root, cursel, .hold_cursor);
        self.collapse_cursors();

        self.clamp(ctx.now);
    }
    pub const select_line_vim_meta: Meta = .{ .description = "Select the line around the cursor (vim)" };

    pub fn select_up(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_up, ctx);
        self.clamp(ctx.now);
    }
    pub const select_up_meta: Meta = .{ .description = "Select up", .arguments = &.{.integer} };

    pub fn select_down(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_down, ctx);
        self.clamp(ctx.now);
    }
    pub const select_down_meta: Meta = .{ .description = "Select down", .arguments = &.{.integer} };

    pub fn select_scroll_up(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_up, ctx);
        self.view.move_up() catch {};
        self.clamp(ctx.now);
    }
    pub const select_scroll_up_meta: Meta = .{ .description = "Select and scroll up", .arguments = &.{.integer} };

    pub fn select_scroll_down(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_down, ctx);
        self.view.move_down(root) catch {};
        self.clamp(ctx.now);
    }
    pub const select_scroll_down_meta: Meta = .{ .description = "Select and scroll down", .arguments = &.{.integer} };

    pub fn select_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_left, ctx);
        self.clamp(ctx.now);
    }
    pub const select_left_meta: Meta = .{ .description = "Select left", .arguments = &.{.integer} };

    pub fn select_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_right, ctx);
        self.clamp(ctx.now);
    }
    pub const select_right_meta: Meta = .{ .description = "Select right", .arguments = &.{.integer} };

    pub fn select_word_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_left, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_left_meta: Meta = .{ .description = "Select left by word", .arguments = &.{.integer} };

    pub fn select_word_left_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_left_vim, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_left_vim_meta: Meta = .{ .description = "Select left by word (vim)", .arguments = &.{.integer} };

    pub fn select_word_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_right, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_right_meta: Meta = .{ .description = "Select right by word", .arguments = &.{.integer} };

    pub fn select_word_right_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_right_vim, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_right_vim_meta: Meta = .{ .description = "Select right by word (vim)", .arguments = &.{.integer} };

    pub fn select_word_right_end_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_right_end_vim, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_right_end_vim_meta: Meta = .{ .description = "Select right by end of word (vim)", .arguments = &.{.integer} };

    pub fn select_word_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_begin, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_begin_meta: Meta = .{ .description = "Select to beginning of word", .arguments = &.{.integer} };

    pub fn select_word_end(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_word_end, ctx);
        self.clamp(ctx.now);
    }
    pub const select_word_end_meta: Meta = .{ .description = "Select to end of word", .arguments = &.{.integer} };

    pub fn select_to_char_left(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_selections_const_arg(root, move_cursor_to_char_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_to_char_left_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_to_char_left_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |*sel| try sel.begin.move_right(root, self.metrics);
        };
        self.with_selections_const_arg(root, move_cursor_to_char_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_to_char_left_vim_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_till_char_left_vim(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |*sel| try sel.begin.move_right(root, self.metrics);
        };
        self.with_selections_const_arg(root, move_cursor_till_char_left, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_till_char_left_vim_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_to_char_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_selections_const_arg(root, move_cursor_to_char_right, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_to_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_till_char_right(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        self.with_selections_const_arg(root, move_cursor_till_char_right, ctx) catch {};
        self.clamp(ctx.now);
    }
    pub const select_till_char_right_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_begin, ctx);
        self.clamp(ctx.now);
    }
    pub const select_begin_meta: Meta = .{ .description = "Select to beginning of line", .arguments = &.{.integer} };

    pub fn smart_select_begin(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, smart_move_cursor_begin, ctx);
        self.clamp(ctx.now);
    }
    pub const smart_select_begin_meta: Meta = .{ .description = "Select to beginning of line (smart)", .arguments = &.{.integer} };

    pub fn select_end(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_end, ctx);
        self.clamp(ctx.now);
    }
    pub const select_end_meta: Meta = .{ .description = "Select to end of line", .arguments = &.{.integer} };

    pub fn select_buffer_begin(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_buffer_begin, ctx);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_buffer_begin_meta: Meta = .{ .description = "Select to start of file", .arguments = &.{.integer} };

    pub fn select_buffer_end(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_const_repeat(root, move_cursor_buffer_end, ctx);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_buffer_end_meta: Meta = .{ .description = "Select to end of file", .arguments = &.{.integer} };

    pub fn select_page_up(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_and_view_const(root, move_cursor_page_up, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_page_up_meta: Meta = .{ .description = "Select page up" };

    pub fn select_page_down(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_and_view_const(root, move_cursor_page_down, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_page_down_meta: Meta = .{ .description = "Select page down" };

    pub fn select_half_page_up(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_and_view_const(root, move_cursor_half_page_up, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_half_page_up_meta: Meta = .{ .description = "Select half a page up" };

    pub fn select_half_page_down(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        try self.with_selections_and_view_const(root, move_cursor_half_page_down, &self.view);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_half_page_down_meta: Meta = .{ .description = "Select half a page down" };

    pub fn select_all(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        const primary = self.get_primary();
        const root = try self.buf_root();
        const sel = primary.enable_selection(root, self.metrics);
        try expand_selection_to_all(root, sel, self.metrics);
        primary.cursor = sel.end;
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_all_meta: Meta = .{ .description = "Select all" };

    fn select_word_at_cursor(self: *Self, cursel: *CurSel) error{Stop}!Selection {
        const root = try self.buf_root();
        const sel = cursel.enable_selection(root, self.metrics);
        defer cursel.check_selection(root, self.metrics);
        sel.normalize();
        try move_cursor_word_begin(root, &sel.begin, self.metrics);
        move_cursor_word_end(root, &sel.end, self.metrics) catch {};
        cursel.cursor = sel.end;
        return sel.*;
    }

    pub fn select_line_at_cursor(self: *Self, root: Buffer.Root, cursel: *CurSel, mode: enum { include_eol, exclude_eol, hold_cursor }) !void {
        const sel = cursel.enable_selection(root, self.metrics);
        sel.normalize();
        try move_cursor_begin(root, &sel.begin, self.metrics);
        move_cursor_end(root, &sel.end, self.metrics) catch {};
        switch (mode) {
            .include_eol => move_cursor_right(root, &sel.end, self.metrics) catch {}, // catch{} because may be impossible to get eol (e.g., we're at eof)
            else => {},
        }
        switch (mode) {
            .hold_cursor => {},
            else => cursel.cursor = sel.end,
        }
    }

    fn selection_reverse(_: Buffer.Root, cursel: *CurSel, _: Buffer.Metrics) !void {
        if (cursel.selection) |*sel| {
            sel.reverse();
            cursel.cursor = sel.end;
        }
    }

    pub fn selections_reverse(self: *Self, ctx: Context) Result {
        const root = try self.buf_root();
        try self.with_cursels_const(root, selection_reverse, self.metrics);
        self.clamp(ctx.now);
    }
    pub const selections_reverse_meta: Meta = .{ .description = "Reverse selection" };

    fn node_at_selection(self: *const Self, sel: Selection, root: Buffer.Root, metrics: Buffer.Metrics) error{Stop}!syntax.Node {
        const syn = self.syntax orelse return error.Stop;
        const node = try syn.node_at_point_range(.{
            .start_point = .{
                .row = @intCast(sel.begin.row),
                .column = @intCast(try root.get_line_width_to_pos(sel.begin.row, sel.begin.col, metrics)),
            },
            .end_point = .{
                .row = @intCast(sel.end.row),
                .column = @intCast(try root.get_line_width_to_pos(sel.end.row, sel.end.col, metrics)),
            },
            .start_byte = 0,
            .end_byte = 0,
        });
        if (node.isNull()) return error.Stop;
        return node;
    }

    fn top_node_at_selection(self: *const Self, sel: Selection, root: Buffer.Root, metrics: Buffer.Metrics) error{Stop}!syntax.Node {
        var node = try self.node_at_selection(sel, root, metrics);
        if (node.isNull()) return node;
        var parent = node.getParent();
        if (parent.isNull()) return node;
        const node_sel = CurSel.selection_from_node(node, root, metrics);
        var parent_sel = CurSel.selection_from_node(parent, root, metrics);
        while (parent_sel.eql(node_sel)) {
            node = parent;
            parent = parent.getParent();
            if (parent.tree == null)
                return node;
            parent_sel = CurSel.selection_from_node(parent, root, metrics);
        }
        return node;
    }

    fn top_node_at_cursel(self: *const Self, cursel: *const CurSel, root: Buffer.Root, metrics: Buffer.Metrics) error{Stop}!syntax.Node {
        const sel = cursel.to_selection(root, metrics);
        return try self.top_node_at_selection(sel, root, metrics);
    }

    fn expand_selection_to_parent_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const sel = cursel.enable_selection(root, metrics).*;
        var node = try self.top_node_at_selection(sel, root, metrics);
        if (node.isNull()) return error.Stop;
        var node_sel = CurSel.selection_from_node(node, root, metrics);
        if (!node_sel.eql(sel)) return cursel.select_node(node, root, metrics);
        node = try cursel.select_parent_node(node, root, metrics);
        while (cursel.selection.?.eql(sel))
            node = try cursel.select_parent_node(node, root, metrics);
    }

    fn expand_selection_cursel(self: *Self, root: Buffer.Root, cursel: *CurSel, _: Allocator) error{Stop}!Buffer.Root {
        cursel.check_selection(root, self.metrics);
        try if (cursel.selection) |_|
            self.expand_selection_to_parent_node(root, cursel, self.metrics) catch |e| switch (e) {
                error.NotFound => error.Stop,
                else => |e_| e_,
            }
        else
            cursel.select_node(try self.top_node_at_cursel(cursel, root, self.metrics), root, self.metrics);
        return root;
    }

    pub fn expand_selection(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        _ = try self.with_cursels_mut_repeat(root, &expand_selection_cursel, try self.buf_a(), ctx);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const expand_selection_meta: Meta = .{ .description = "Expand selection to AST parent node" };

    fn shrink_selection_to_child_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const sel = cursel.enable_selection(root, metrics).*;
        const node = try self.node_at_selection(sel, root, metrics);
        if (node.isNull() or node.getChildCount() == 0) return error.Stop;
        const child = node.getChild(0);
        if (child.isNull()) return error.Stop;
        return cursel.select_node(child, root, metrics);
    }

    fn shrink_selection_to_named_child_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const sel = cursel.enable_selection(root, metrics).*;
        const node = try self.node_at_selection(sel, root, metrics);
        if (node.isNull() or node.getNamedChildCount() == 0) return error.Stop;
        const child = node.getNamedChild(0);
        if (child.isNull()) return error.Stop;
        return cursel.select_node(child, root, metrics);
    }

    fn shrink_selection_cursel_unnamed(self: *Self, root: Buffer.Root, cursel: *CurSel, _: Allocator) error{Stop}!Buffer.Root {
        if (cursel.selection) |_|
            try self.shrink_selection_to_child_node(root, cursel, self.metrics)
        else
            cursel.select_node(try self.top_node_at_cursel(cursel, root, self.metrics), root, self.metrics);
        return root;
    }

    fn shrink_selection_cursel(self: *Self, root: Buffer.Root, cursel: *CurSel, _: Allocator) error{Stop}!Buffer.Root {
        if (cursel.selection) |_|
            try self.shrink_selection_to_named_child_node(root, cursel, self.metrics)
        else
            cursel.select_node(try self.top_node_at_cursel(cursel, root, self.metrics), root, self.metrics);
        return root;
    }

    pub fn shrink_selection(self: *Self, ctx: Context) Result {
        var unnamed: bool = false;
        _ = ctx.args.match(.{tp.extract(&unnamed)}) catch false;

        try self.send_editor_jump_source();
        const root = try self.buf_root();
        _ = if (unnamed)
            try self.with_cursels_mut_repeat(root, &shrink_selection_cursel_unnamed, try self.buf_a(), .empty_from(ctx))
        else
            try self.with_cursels_mut_repeat(root, &shrink_selection_cursel, try self.buf_a(), .empty_from(ctx));
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const shrink_selection_meta: Meta = .{ .description = "Shrink selection to first AST child node" };

    fn select_next_sibling_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const node = try self.top_node_at_cursel(cursel, root, metrics);
        if (node.isNull()) return error.Stop;
        const sibling = syntax.Node.externs.ts_node_next_sibling(node);
        if (sibling.isNull()) return error.Stop;
        return cursel.select_node(sibling, root, metrics);
    }

    fn select_next_named_sibling_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const node = try self.top_node_at_cursel(cursel, root, metrics);
        if (node.isNull()) return error.Stop;
        const sibling = syntax.Node.externs.ts_node_next_named_sibling(node);
        if (sibling.isNull()) return error.Stop;
        return cursel.select_node(sibling, root, metrics);
    }

    pub fn select_next_sibling(self: *Self, ctx: Context) Result {
        var unnamed: bool = false;
        _ = ctx.args.match(.{tp.extract(&unnamed)}) catch false;
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        const cursel = self.get_primary();
        cursel.check_selection(root, self.metrics);
        if (cursel.selection) |_| {
            try if (unnamed)
                self.select_next_sibling_node(root, cursel, self.metrics)
            else
                self.select_next_named_sibling_node(root, cursel, self.metrics);
        } else cursel.select_node(try self.top_node_at_cursel(cursel, root, self.metrics), root, self.metrics);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_next_sibling_meta: Meta = .{ .description = "Move selection to next AST sibling node" };

    fn select_prev_sibling_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const node = try self.top_node_at_cursel(cursel, root, metrics);
        if (node.isNull()) return error.Stop;
        const sibling = syntax.Node.externs.ts_node_prev_sibling(node);
        if (sibling.isNull()) return error.Stop;
        return cursel.select_node(sibling, root, metrics);
    }

    fn select_prev_named_sibling_node(self: *Self, root: Buffer.Root, cursel: *CurSel, metrics: Buffer.Metrics) !void {
        const node = try self.top_node_at_cursel(cursel, root, metrics);
        if (node.isNull()) return error.Stop;
        const sibling = syntax.Node.externs.ts_node_prev_named_sibling(node);
        if (sibling.isNull()) return error.Stop;
        return cursel.select_node(sibling, root, metrics);
    }

    pub fn select_prev_sibling(self: *Self, ctx: Context) Result {
        var unnamed: bool = false;
        _ = ctx.args.match(.{tp.extract(&unnamed)}) catch false;
        try self.send_editor_jump_source();
        const root = try self.buf_root();
        const cursel = self.get_primary();
        cursel.check_selection(root, self.metrics);
        try if (unnamed)
            self.select_prev_sibling_node(root, cursel, self.metrics)
        else
            self.select_prev_named_sibling_node(root, cursel, self.metrics);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_prev_sibling_meta: Meta = .{ .description = "Move selection to previous AST sibling node" };

    pub fn insert_snippet(self: *Self, snippet_text_: []const u8, text_edits: cbor.Raw, now: std.Io.Timestamp) Result {
        var snippet_buf: std.ArrayList(u8) = .empty;
        defer snippet_buf.deinit(self.allocator);
        const snippet_text = switch (self.indent_mode) {
            .tabs => snippet_text_,
            .spaces, .auto => blk: {
                const space = "                                ";
                for (snippet_text_) |c| try if (c == '\t')
                    snippet_buf.appendSlice(self.allocator, space[0..self.indent_size])
                else
                    snippet_buf.append(self.allocator, c);
                break :blk snippet_buf.items;
            },
        };
        self.logger.print("snippet: {s}", .{snippet_text});
        const value = try snippet.parse(self.allocator, snippet_text, snippet_variables.resolve);
        defer value.deinit(self.allocator);

        const b = try self.buf_for_update();
        var root = try self.apply_text_edits(b.root, text_edits, b.allocator);
        const primary = self.get_primary();
        const cursor = if (primary.selection) |sel| sel.begin else primary.cursor;
        const eol_mode = try self.buf_eol_mode();
        var cursor_pos: usize = 0;
        _ = try root.get_range(.{
            .begin = .{ .row = 0, .col = 0 },
            .end = cursor,
        }, null, &cursor_pos, null, self.metrics);

        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = try self.insert(root, cursel, value.text, b.allocator);
        };
        try self.update_buf(root, now);
        self.clamp(now);

        if (self.has_secondary_cursors())
            return;

        self.cancel_all_tabstops();
        for (value.tabstops) |ts| {
            var cursels: std.ArrayList(CurSel) = .empty;
            for (ts) |placeholder| {
                const ts_begin_pos = cursor_pos + placeholder.begin.@"0";
                const ts_begin = root.byte_offset_to_line_and_col(ts_begin_pos, self.metrics, eol_mode);
                const ts_end = if (placeholder.end) |end| blk: {
                    if (end.@"0" == placeholder.begin.@"0") break :blk null;
                    const ts_end_pos = cursor_pos + end.@"0";
                    break :blk root.byte_offset_to_line_and_col(ts_end_pos, self.metrics, eol_mode);
                } else null;
                const p = (try cursels.addOne(self.allocator));
                p.* = if (ts_end) |ts_end_| .{
                    .cursor = ts_end_,
                    .selection = .{ .begin = ts_begin, .end = ts_end_ },
                } else .{
                    .cursor = ts_begin,
                };
                if (p.selection) |sel| self.add_match_from_selection(sel);
            }
            (try self.cursels_tabstops.addOne(self.allocator)).* = try cursels.toOwnedSlice(self.allocator);
        }
        _ = self.pop_tabstop();
    }

    pub fn get_last_trigger_char(self: *Self) ?u8 {
        const root = self.buf_root() catch return null;
        var cursor = self.get_primary().cursor;
        cursor.move_left(root, self.metrics) catch return null;
        const egc, _, _ = cursor.egc_at(root, self.metrics) catch return null;
        const char = if (egc.len == 1) egc[0] else return null;
        return if (self.is_event_trigger(char, .insert)) char else null;
    }

    /// VS Code's default word separators, used for completions without a server provided range
    const lsp_default_word_separators = "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?";

    fn is_lsp_default_word_separator(egc: []const u8) bool {
        if (egc.len == 0) return true;
        return switch (egc[0]) {
            ' ', '\t', '\r', '\n' => true,
            else => |c| std.mem.indexOfScalar(u8, lsp_default_word_separators, c) != null,
        };
    }

    fn is_completion_boundary_left(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics, triggers: []const TriggerSymbol) bool {
        if (cursor.col == 0) return true;
        var next = cursor.*;
        next.move_left(root, metrics) catch return true;
        const egc_left, _, _ = next.egc_at(root, metrics) catch return true;
        if (is_lsp_default_word_separator(egc_left)) return true;
        const c = egc_left[0];
        for (triggers) |t| if (c == t.char) return true;
        return false;
    }

    fn is_completion_boundary_at_cursor(root: Buffer.Root, cursor: *const Cursor, metrics: Buffer.Metrics, triggers: []const TriggerSymbol) bool {
        var pos = cursor.*;
        const egc, _, _ = pos.egc_at(root, metrics) catch return true;
        if (is_lsp_default_word_separator(egc)) return true;
        const c = egc[0];
        for (triggers) |t| if (c == t.char) return true;
        return false;
    }

    pub fn guest_completion_range(self: *Self, mode: @import("config").CompletionInsertMode) Selection {
        var cursel = self.get_primary().*;
        var sel = Selection.from_cursor(&cursel.cursor);
        if (cursel.cursor.col == 0) return sel;
        const root = self.buf_root() catch return sel;

        while (!is_completion_boundary_left(root, &sel.begin, self.metrics, self.get_event_triggers(.insert).items))
            move_cursor_left(root, &sel.begin, self.metrics) catch return sel;

        if (mode == .replace)
            while (!is_completion_boundary_at_cursor(root, &sel.end, self.metrics, self.get_event_triggers(.insert).items))
                move_cursor_right(root, &sel.end, self.metrics) catch return sel;
        return sel;
    }

    fn replicate_selection(self: *Self, sel: Selection) void {
        if (sel.begin.row != sel.end.row) return;
        const primary = self.get_primary();
        const cursor = primary.cursor;

        const dist_begin = cursor.col - sel.begin.col;
        const dist_end = sel.end.col - cursor.col;

        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            var s = Selection.from_cursor(&cursel.cursor);
            s.begin.col -|= dist_begin;
            s.end.col += dist_end;
            cursel.selection = s;
        };
    }

    pub fn insert_completion(self: *Self, sel: Selection, text: []const u8, insertTextFormat: usize, text_edits_: cbor.Raw, item: cbor.Raw, now: std.Io.Timestamp) Result {
        const text_edits = self.completion_text_edits(item, text_edits_);
        defer if (!self.completion_resolve.apply_on_arrival) self.reset_completion_resolve();

        if (self.has_secondary_cursors())
            self.replicate_selection(sel);
        self.get_primary().selection = sel;

        switch (insertTextFormat) {
            2 => try self.insert_snippet(text, text_edits, now),
            else => try self.insert_cursels_with_text_edits(text, text_edits, now),
        }
    }

    pub fn insert_completion_at_cursor(self: *Self, text: []const u8, insertTextFormat: usize, text_edits: cbor.Raw, item: cbor.Raw, now: std.Io.Timestamp) Result {
        const primary = self.get_primary();
        const sel = primary.selection orelse Selection.from_cursor(&primary.cursor);
        return self.insert_completion(sel, text, insertTextFormat, text_edits, item, now);
    }

    fn has_text_edits(text_edits: cbor.Raw) bool {
        return !EditSet.is_empty(text_edits);
    }

    fn completion_item_has_data(item: cbor.Raw) bool {
        var iter = item.bytes;
        var len = cbor.decodeMapHeader(&iter) catch return false;
        while (len > 0) : (len -= 1) {
            var field_name: []const u8 = undefined;
            if (!(cbor.matchString(&iter, &field_name) catch return false)) return false;
            if (std.mem.eql(u8, field_name, "data"))
                return !(cbor.matchValue(&iter, cbor.null_) catch return false);
            cbor.skipValue(&iter) catch return false;
        }
        return false;
    }

    fn has_language_server(self: *const Self) bool {
        const ft = self.file_type orelse return false;
        return if (ft.language_server) |ls| ls.len > 0 else false;
    }

    fn can_resolve_completions(self: *const Self) bool {
        const ft = self.file_type orelse return false;
        const ls = ft.language_server orelse return false;
        if (ls.len == 0) return false;
        const info = (tui.mainview() orelse return false).lsp_info.table.get(ls[0]) orelse return false;
        return info.resolve_provider;
    }

    fn reset_completion_resolve(self: *Self) void {
        if (self.completion_resolve.text_edits) |text_edits| self.allocator.free(text_edits);
        self.completion_resolve = .{};
    }

    pub fn resolve_completion(self: *Self, item: cbor.Raw, text_edits: cbor.Raw) void {
        if (CompletionItemSource.of(item) != .lsp) return;
        const token: u32 = @max(1, @as(u32, @truncate(std.hash.Wyhash.hash(0, item.bytes))));
        if (self.completion_resolve.token == token) return;
        self.reset_completion_resolve();
        if (item.bytes.len == 0 or has_text_edits(text_edits)) return;
        if (!completion_item_has_data(item) and !self.can_resolve_completions()) return;
        self.completion_resolve.token = token;
        project_manager.completion_resolve(self.file_path orelse return, token, item) catch |e|
            self.logger.err("completion_resolve", e);
    }

    fn completion_text_edits(self: *Self, item: cbor.Raw, text_edits: cbor.Raw) cbor.Raw {
        if (has_text_edits(text_edits)) return text_edits;
        self.resolve_completion(item, text_edits);
        const resolve = &self.completion_resolve;
        if (resolve.token == 0) return text_edits;
        if (resolve.text_edits) |resolved| return .{ .bytes = resolved };
        resolve.apply_on_arrival = true;
        return text_edits;
    }

    pub fn completion_resolved(self: *Self, token: u32, text_edits: cbor.Raw, now: std.Io.Timestamp) Result {
        const resolve = &self.completion_resolve;
        if (resolve.token != token) return;
        if (cbor.match(text_edits.bytes, cbor.null_) catch false)
            return self.reset_completion_resolve();
        if (!resolve.apply_on_arrival) {
            if (resolve.text_edits) |old| self.allocator.free(old);
            resolve.text_edits = try self.allocator.dupe(u8, text_edits.bytes);
            return;
        }
        self.reset_completion_resolve();
        if (!has_text_edits(text_edits)) return;
        const b = try self.buf_for_update();
        const root = try self.apply_text_edits(b.root, text_edits, b.allocator);
        try self.update_buf(root, now);
        self.clamp(now);
    }

    pub fn apply_buffer_text_edits(self: *Self, text_edits: cbor.Raw, now: std.Io.Timestamp) Result {
        const b = try self.buf_for_update();
        const root = try self.apply_text_edits(b.root, text_edits, b.allocator);
        try self.update_buf(root, now);
        self.clamp(now);
        self.need_render();
    }

    fn EditSetDocument(Nudger: type) type {
        return struct {
            nudger: Nudger,
            cursels: *CurSel.List,
            metrics: Buffer.Metrics,
            base: Buffer.Root,
            root: Buffer.Root,
            allocator: Allocator,

            pub fn hash(doc: *const @This()) EditSet.Hash {
                return doc.root.hash();
            }

            pub fn replace(doc: *@This(), edit: EditSet.Edit) !void {
                const pos: Selection = .{
                    .begin = .{ .row = edit.begin.row, .col = edit.begin.pos },
                    .end = .{ .row = edit.end.row, .col = edit.end.pos },
                };
                doc.root = try apply_text_edit(doc.nudger, doc.cursels, doc.root, pos.from_pos(doc.base, doc.metrics), edit.text, doc.allocator, doc.metrics);
            }
        };
    }

    fn apply_text_edits_nudged(allocator: Allocator, cursels: *CurSel.List, root: Buffer.Root, text_edits: cbor.Raw, buffer_allocator: Allocator, metrics: Buffer.Metrics) !Buffer.Root {
        var doc: EditSetDocument(CurSelsNudger) = .{
            .nudger = .{ .cursels = cursels },
            .cursels = cursels,
            .metrics = metrics,
            .base = root,
            .root = root,
            .allocator = buffer_allocator,
        };
        try EditSet.apply(allocator, text_edits, &doc);
        return doc.root;
    }

    fn apply_text_edits(self: *Self, root: Buffer.Root, text_edits: cbor.Raw, allocator: Allocator) !Buffer.Root {
        if (text_edits.bytes.len == 0) return root;
        var saved = try self.cursels.clone(self.allocator);
        defer saved.deinit(self.allocator);
        var doc: EditSetDocument(*Self) = .{
            .nudger = self,
            .cursels = &self.cursels,
            .metrics = self.metrics,
            .base = root,
            .root = root,
            .allocator = allocator,
        };
        EditSet.apply(self.allocator, text_edits, &doc) catch |e| {
            std.mem.swap(CurSel.List, &self.cursels, &saved);
            log_edit_set_error(self.file_path orelse "", text_edits, e);
            return e;
        };
        return doc.root;
    }

    fn apply_text_edit(nudger: anytype, cursels: *CurSel.List, root: Buffer.Root, sel: Selection, text: []const u8, allocator: Allocator, metrics: Buffer.Metrics) !Buffer.Root {
        var cursel: CurSel = .{ .cursor = sel.end };
        var root_ = root;
        if (text.len > 0) {
            cursel.cursor.row, cursel.cursor.col, root_ = try root.insert_chars(sel.end.row, sel.end.col, text, allocator, metrics);
            nudger.nudge_insert(.insert(.{ .begin = sel.end, .end = cursel.cursor }, root, root_, metrics), &cursel, text.len);
        }
        if (!sel.empty()) {
            const primary = primary_index(cursels.items);
            root_, _, _ = try delete_range_nudged(nudger, root_, &cursel, sel, allocator, metrics);
            // an edit must not remove the primary cursor, move it to the end of the edited range
            if (primary) |idx| if (cursels.items[idx] == null) {
                cursels.items[idx] = .{ .cursor = cursel.cursor };
            };
        }
        return root_;
    }

    fn primary_index(cursels: []const ?CurSel) ?usize {
        var idx = cursels.len;
        while (idx > 0) : (idx -= 1)
            if (cursels[idx - 1]) |_| return idx - 1;
        return null;
    }

    pub fn update_completion_cursels(self: *Self, sel: Selection, text: []const u8, now: std.Io.Timestamp) Result {
        const b = self.buf_for_update() catch return;
        if (self.has_secondary_cursors())
            self.replicate_selection(sel);
        self.get_primary().selection = sel;
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = if (text.len > 0)
                try self.insert(root, cursel, text, b.allocator)
            else
                try self.delete_selection(root, cursel, b.allocator);
        };
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            cursel.selection = null;
        };
        try self.update_buf(root, now);
        self.clamp(now);
    }

    pub fn insert_cursels(self: *Self, chars: []const u8, now: std.Io.Timestamp) Result {
        return self.insert_cursels_with_text_edits(chars, .empty, now);
    }

    fn insert_cursels_with_text_edits(self: *Self, chars: []const u8, text_edits: cbor.Raw, now: std.Io.Timestamp) Result {
        const b = try self.buf_for_update();
        var root = try self.apply_text_edits(b.root, text_edits, b.allocator);
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = try self.insert(root, cursel, chars, b.allocator);
        };
        try self.update_buf(root, now);
        self.clamp(now);
    }

    pub fn insert_chars(self: *Self, ctx: Context) Result {
        var chars: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&chars)}))
            return error.InvalidInsertCharsArgument;
        return self.insert_cursels(chars, ctx.now);
    }
    pub const insert_chars_meta: Meta = .{ .arguments = &.{.string} };

    pub fn insert_line(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            root = try self.insert(root, cursel, "\n", b.allocator);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const insert_line_meta: Meta = .{ .description = "Insert line" };

    fn generate_leading_ws(self: *Self, writer: *std.Io.Writer, leading_ws: usize) !void {
        return switch (self.indent_mode) {
            .spaces, .auto => generate_leading_spaces(writer, leading_ws),
            .tabs => generate_leading_tabs(writer, leading_ws, self.tab_width),
        };
    }

    fn generate_leading_spaces(writer: *std.Io.Writer, leading_ws: usize) !void {
        var width = leading_ws;
        while (width > 0) : (width -= 1)
            try writer.writeByte(' ');
    }

    fn generate_leading_tabs(writer: *std.Io.Writer, leading_ws: usize, tab_width: usize) !void {
        var width = leading_ws;
        while (width > 0) if (width >= tab_width) {
            width -= tab_width;
            try writer.writeByte('\t');
        } else {
            width -= 1;
            try writer.writeByte(' ');
        };
    }

    const WSCollapseMode = enum { leave_ws, collapse_ws };

    fn cursel_smart_insert_line(self: *Self, root: Buffer.Root, cursel: *CurSel, b_allocator: std.mem.Allocator, mode: WSCollapseMode) !Buffer.Root {
        const row = cursel.cursor.row;
        const leading_ws = find_first_non_ws(root, row, self.metrics);
        var sfa_buf: [512]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        var stream: std.Io.Writer.Allocating = .init(sfa_allocator);
        defer stream.deinit();
        const writer = &stream.writer;
        _ = try writer.write("\n");
        try self.generate_leading_ws(writer, leading_ws);
        var root_ = try self.insert(root, cursel, stream.written(), b_allocator);
        if (mode == .collapse_ws)
            root_ = self.collapse_trailing_ws_line(root_, row, b_allocator);
        const leading_ws_ = find_first_non_ws(root_, cursel.cursor.row, self.metrics);
        if (leading_ws_ > leading_ws and leading_ws_ > cursel.cursor.col) {
            const sel = cursel.enable_selection(root_, self.metrics);
            sel.* = .{
                .begin = .{ .row = cursel.cursor.row, .col = cursel.cursor.col },
                .end = .{ .row = cursel.cursor.row, .col = leading_ws_ },
            };
            root_ = self.delete_selection(root_, cursel, b_allocator) catch root_;
        }
        return root_;
    }

    pub fn smart_insert_line(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            var indent_extra = true;
            const smart_brace_indent = blk: {
                var sel = Selection.from_cursor(&cursel.cursor);
                move_cursor_left(root, &sel.begin, self.metrics) catch break :blk false;
                const egc_left, _, _ = sel.end.egc_at(root, self.metrics) catch break :blk false;
                const egc_right, _, _ = sel.begin.egc_at(root, self.metrics) catch break :blk false;
                if (std.mem.eql(u8, egc_right, "[") and std.mem.eql(u8, egc_left, "]")) {
                    indent_extra = false;
                    break :blk true;
                }
                break :blk (std.mem.eql(u8, egc_right, "{") and std.mem.eql(u8, egc_left, "}")) or
                    (std.mem.eql(u8, egc_right, "(") and std.mem.eql(u8, egc_left, ")"));
            };

            root = try self.cursel_smart_insert_line(root, cursel, b.allocator, .collapse_ws);

            if (smart_brace_indent) {
                const cursor = cursel.cursor;
                root = try self.cursel_smart_insert_line(root, cursel, b.allocator, .leave_ws);
                cursel.cursor = cursor;
                if (indent_extra)
                    root = try self.indent_cursel(root, cursel, b.allocator);
            }
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_insert_line_meta: Meta = .{ .description = "Insert line (smart)" };

    pub fn insert_line_before(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            try move_cursor_begin(root, &cursel.cursor, self.metrics);
            root = try self.insert(root, cursel, "\n", b.allocator);
            try move_cursor_left(root, &cursel.cursor, self.metrics);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const insert_line_before_meta: Meta = .{ .description = "Insert line before" };

    pub fn smart_insert_line_before(self: *Self, ctx: Context) Result {
        if (tui.config().terminal_send_on_smart_insert_line_before and
            self.cursor_count() == 1 and
            self.get_primary().selection != null)
            return self.send_selection_to_terminal(.empty_from(ctx));

        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const leading_ws = @min(find_first_non_ws(root, cursel.cursor.row, self.metrics), cursel.cursor.col);
            try move_cursor_begin(root, &cursel.cursor, self.metrics);
            root = try self.insert(root, cursel, "\n", b.allocator);
            const row = cursel.cursor.row;
            try move_cursor_left(root, &cursel.cursor, self.metrics);
            var sfa_buf: [512]u8 = undefined;
            var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
            const sfa_allocator = sfa.allocator();
            var stream: std.Io.Writer.Allocating = .init(sfa_allocator);
            defer stream.deinit();
            try self.generate_leading_ws(&stream.writer, leading_ws);
            if (stream.written().len > 0)
                root = try self.insert(root, cursel, stream.written(), b.allocator);
            root = self.collapse_trailing_ws_line(root, row, b.allocator);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_insert_line_before_meta: Meta = .{ .description = "Insert line before (smart)" };

    pub fn insert_line_after(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            try move_cursor_end(root, &cursel.cursor, self.metrics);
            root = try self.insert(root, cursel, "\n", b.allocator);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const insert_line_after_meta: Meta = .{ .description = "Insert line after" };

    pub fn smart_insert_line_after(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            const leading_ws = @min(find_first_non_ws(root, cursel.cursor.row, self.metrics), cursel.cursor.col);
            const row = cursel.cursor.row;
            try move_cursor_end(root, &cursel.cursor, self.metrics);
            var sfa_buf: [512]u8 = undefined;
            var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
            const sfa_allocator = sfa.allocator();
            var stream: std.Io.Writer.Allocating = .init(sfa_allocator);
            defer stream.deinit();
            try stream.writer.writeAll("\n");
            try self.generate_leading_ws(&stream.writer, leading_ws);
            if (stream.written().len > 0)
                root = try self.insert(root, cursel, stream.written(), b.allocator);
            root = self.collapse_trailing_ws_line(root, row, b.allocator);
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_insert_line_after_meta: Meta = .{ .description = "Insert line after (smart)" };

    pub fn smart_buffer_append(self: *Self, ctx: Context) Result {
        var chars: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&chars)}))
            return error.InvalidInsertCharsArgument;
        const b = try self.buf_for_update();
        var root = b.root;
        var cursel: CurSel = .{};
        cursel.cursor.move_buffer_end(root, self.metrics);
        root = try self.insert(root, &cursel, chars, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_buffer_append_meta: Meta = .{ .arguments = &.{.string} };

    pub fn smart_insert_pair(self: *Self, ctx: Context) Result {
        var chars_left: []const u8 = undefined;
        var chars_right: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&chars_left), tp.extract(&chars_right) }))
            return error.InvalidSmartInsertPairArguments;
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |_| {
                root = try insert_pair_around_selection(self, root, cursel, chars_left, chars_right, b.allocator);
            } else blk: {
                const egc, _, _ = cursel.cursor.egc_at(root, self.metrics) catch {
                    root = try self.insert(root, cursel, chars_left, b.allocator);
                    root = try self.insert(root, cursel, chars_right, b.allocator);
                    cursel.cursor.move_left(root, self.metrics) catch {};
                    break :blk;
                };
                if (std.mem.eql(u8, egc, chars_left)) {
                    cursel.cursor.move_right(root, self.metrics) catch {};
                } else {
                    root = try self.insert(root, cursel, chars_left, b.allocator);
                    root = try self.insert(root, cursel, chars_right, b.allocator);
                    cursel.cursor.move_left(root, self.metrics) catch {};
                }
            }
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_insert_pair_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn smart_insert_pair_close(self: *Self, ctx: Context) Result {
        var chars_left: []const u8 = undefined;
        var chars_right: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&chars_left), tp.extract(&chars_right) }))
            return error.InvalidSmartInsertPairArguments;
        const b = try self.buf_for_update();
        var root = b.root;
        for (self.cursels.items) |*cursel_| if (cursel_.*) |*cursel| {
            if (cursel.selection) |_| {
                root = try insert_pair_around_selection_close(self, root, cursel, chars_left, chars_right, b.allocator);
                cursel.disable_selection(root, self.metrics);
            } else blk: {
                const egc, _, _ = cursel.cursor.egc_at(root, self.metrics) catch {
                    root = try self.insert(root, cursel, chars_right, b.allocator);
                    break :blk;
                };
                if (std.mem.eql(u8, egc, chars_right)) {
                    cursel.cursor.move_right(root, self.metrics) catch {
                        root = try self.insert(root, cursel, chars_right, b.allocator);
                    };
                } else {
                    root = try self.insert(root, cursel, chars_right, b.allocator);
                }
            }
        };
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const smart_insert_pair_close_meta: Meta = .{ .arguments = &.{ .string, .string } };

    fn insert_pair_at_selection_edges(inserter: anytype, root: Buffer.Root, cursel: *CurSel, chars_left: []const u8, chars_right: []const u8, allocator: Allocator) !struct { Buffer.Root, CurSel, Cursor } {
        const sel = &(cursel.selection orelse return error.Stop);
        const chars_begin, const chars_end = if (sel.is_reversed())
            .{ chars_right, chars_left }
        else
            .{ chars_left, chars_right };
        var begin: CurSel = .{ .cursor = sel.begin };
        var root_ = try inserter.insert(root, &begin, chars_begin, allocator);
        const inside = cursel.*;
        var end: CurSel = .{ .cursor = sel.end };
        root_ = try inserter.insert(root_, &end, chars_end, allocator);
        return .{ root_, inside, end.cursor };
    }

    pub fn insert_pair_around_selection(inserter: anytype, root: Buffer.Root, cursel: *CurSel, chars_left: []const u8, chars_right: []const u8, allocator: Allocator) !Buffer.Root {
        const root_, const inside, _ = try insert_pair_at_selection_edges(inserter, root, cursel, chars_left, chars_right, allocator);
        if (inside.is_cursor_only()) cursel.* = inside;
        return root_;
    }

    pub fn insert_pair_around_selection_close(inserter: anytype, root: Buffer.Root, cursel: *CurSel, chars_left: []const u8, chars_right: []const u8, allocator: Allocator) !Buffer.Root {
        const root_, const inside, const after_end = try insert_pair_at_selection_edges(inserter, root, cursel, chars_left, chars_right, allocator);
        const end_pos = (inside.selection orelse return root_).end;
        const sel = &(cursel.selection orelse return root_);
        if (sel.end.eql(end_pos)) {
            if (cursel.cursor.eql(end_pos)) cursel.cursor = after_end;
            sel.end = after_end;
        }
        return root_;
    }

    fn update_syntax(self: *Self, now: std.Io.Timestamp) !void {
        const buffer = self.buffer orelse return error.Stop;
        const root = buffer.root;
        const eol_mode = try self.buf_eol_mode();
        if (!self.syntax_refresh_full and self.syntax_last_rendered_root == root)
            return;
        if (self.syntax_job) |_| return;
        if (try self.start_syntax_job(buffer, root, eol_mode)) return;
        var kind: enum { full, incremental, none } = .none;
        var edit_count: usize = 0;
        const start_time = root_mod.get_now().toMilliseconds();
        if (self.syntax) |syn| {
            if (self.syntax_no_render) {
                const frame = tracy.initZone(@src(), .{ .name = "editor reset syntax" });
                defer frame.deinit();
                syn.reset();
                self.syntax_last_rendered_root = null;
                self.syntax_refresh_full = false;
                return;
            }
            if (!self.syntax_incremental_reparse)
                self.syntax_refresh_full = true;
            if (self.syntax_last_rendered_root == null)
                self.syntax_refresh_full = true;
            const content = buffer.store_to_string_cached(root, eol_mode);
            if (self.syntax_refresh_full) {
                {
                    const frame = tracy.initZone(@src(), .{ .name = "editor reset syntax" });
                    defer frame.deinit();
                    syn.reset();
                }
                {
                    const frame = tracy.initZone(@src(), .{ .name = "editor refresh_full syntax" });
                    defer frame.deinit();
                    try syn.refresh_full(content);
                }
                kind = .full;
                self.syntax_last_rendered_root = root;
                self.syntax_refresh_full = false;
            } else {
                if (self.syntax_last_rendered_root) |root_src| {
                    self.syntax_last_rendered_root = null;
                    // check if the roots differ too much for a diff
                    const diff = try buffer.edit_set_between(root_src, root, eol_mode) orelse {
                        self.syntax_refresh_full = true;
                        return self.update_syntax(now);
                    };
                    {
                        const frame = tracy.initZone(@src(), .{ .name = "editor diff syntax" });
                        defer frame.deinit();
                        const edits = try self.syntax_byte_edits(diff, root_src, eol_mode);
                        defer self.allocator.free(edits);
                        // tree-sitter takes the edits one after the other, last edit first keeps the offsets valid
                        var index = edits.len;
                        while (index > 0) {
                            index -= 1;
                            syntax_process_edit(syn, edits[index]);
                        }
                        edit_count = edits.len;
                    }
                    {
                        const frame = tracy.initZone(@src(), .{ .name = "editor refresh syntax" });
                        defer frame.deinit();
                        try syn.refresh_from_string(content);
                    }
                    self.syntax_last_rendered_root = root;
                    kind = .incremental;
                }
            }
        } else {
            const content = buffer.store_to_string_cached(root, eol_mode);
            self.syntax = file_type_config.create_syntax_guess_file_type(self.allocator, content, self.file_path, tui.query_cache()) catch |e| switch (e) {
                error.NotFound => null,
                else => return e,
            };
            if (!self.syntax_no_render) {
                if (self.syntax) |syn| {
                    const frame = tracy.initZone(@src(), .{ .name = "editor parse syntax" });
                    defer frame.deinit();
                    try syn.refresh_full(content);
                    self.syntax_last_rendered_root = root;
                }
            }
        }
        const end_time = root_mod.get_now().toMilliseconds();
        if (kind == .full or kind == .incremental) {
            const update_time = end_time - start_time;
            self.syntax_incremental_reparse = update_time >= syntax_full_reparse_time_limit;
            if (self.syntax_report_timing)
                self.logger.print("syntax update {t} time: {d}ms ({d} edits)", .{ kind, update_time, edit_count });
        }
    }

    const SyntaxJob = struct {
        id: syntax_worker.Job,
        root: Buffer.Root,
        start_time: i64,
    };

    fn syntax_in_background(root: Buffer.Root) bool {
        return switch (tui.config().background_syntax) {
            .auto => root.lines() > tui.config().background_syntax_threshold,
            .always => true,
            .never => false,
        };
    }

    fn start_syntax_job(self: *Self, buffer: *Buffer, root: Buffer.Root, eol_mode: Buffer.EolMode) !bool {
        if (self.syntax_no_render or !syntax_in_background(root)) return false;
        if (self.syntax) |_| if (!self.syntax_refresh_full and self.syntax_incremental_reparse and self.syntax_last_rendered_root != null)
            return false;
        const file_type = self.file_type orelse return false;
        const parser = file_type.parser orelse file_type.name;
        _ = syntax.FileType.get_by_name_static(parser) orelse return false;
        if (self.syntax_worker == null) self.syntax_worker = try syntax_worker.create();
        self.syntax_job = .{
            .id = try self.syntax_worker.?.parse(parser, buffer.share_text(eol_mode), tui.query_cache()),
            .root = root,
            .start_time = root_mod.get_now().toMilliseconds(),
        };
        if (self.syntax) |syn| syn.reset();
        self.syntax_last_rendered_root = null;
        return true;
    }

    pub fn syntax_job_filter(self: *Self, _: tp.pid_ref, m: tp.message) MessageFilter.Error!bool {
        var id: syntax_worker.Job = 0;
        const result = syntax_worker.match_result(m, &id) orelse return false;
        const job = self.syntax_job orelse return false;
        if (job.id != id) return false;
        self.syntax_job = null;
        self.syntax_last_rendered_root = job.root;
        self.syntax_refresh_full = false;
        switch (result) {
            .syntax => |syn| {
                if (self.syntax) |old| old.destroy();
                self.syntax = syn;
                self.syntax_incremental_reparse = true;
                if (self.syntax_no_render) {
                    syn.reset();
                    self.syntax_last_rendered_root = null;
                }
                if (self.syntax_report_timing)
                    self.logger.print("syntax update background time: {d}ms", .{root_mod.get_now().toMilliseconds() - job.start_time});
            },
            .failed => |err| {
                self.syntax_incremental_reparse = false;
                self.logger.print_err("syntax", "background parse failed: {s}", .{err});
            },
        }
        tui.need_render(@src());
        return true;
    }

    fn syntax_byte_edits(self: *Self, diff: *const Buffer.EditSetCache, root_src: Buffer.Root, eol_mode: Buffer.EolMode) ![]EditSet.ByteEdit {
        const byte_ranges = diff.byte_ranges orelse {
            var old_content: std.Io.Writer.Allocating = .init(self.allocator);
            defer old_content.deinit();
            try root_src.store_node(&old_content.writer, eol_mode);
            return EditSet.byte_edits(self.allocator, .{ .bytes = diff.edit_set }, old_content.written());
        };
        const edits = try self.allocator.alloc(EditSet.ByteEdit, byte_ranges.len);
        errdefer self.allocator.free(edits);
        var iter: EditSet.Iterator = try .init(.{ .bytes = diff.edit_set });
        for (edits, byte_ranges) |*byte_edit, range| {
            const edit = try iter.next() orelse return error.InvalidEditSet;
            byte_edit.* = .{ .begin = range.begin, .end = range.end, .text = edit.text, .begin_position = edit.begin, .end_position = edit.end };
        }
        return edits;
    }

    fn syntax_process_edit(syn: *syntax, edit: EditSet.ByteEdit) void {
        const new_end = edit.new_end_position();
        syn.edit(.{
            .start_byte = @intCast(edit.begin),
            .old_end_byte = @intCast(edit.end),
            .new_end_byte = @intCast(edit.begin + edit.text.len),
            .start_point = .{ .row = @intCast(edit.begin_position.row), .column = @intCast(edit.begin_position.pos) },
            .old_end_point = .{ .row = @intCast(edit.end_position.row), .column = @intCast(edit.end_position.pos) },
            .new_end_point = .{ .row = @intCast(new_end.row), .column = @intCast(new_end.pos) },
        });
    }

    fn reset_syntax(self: *Self) void {
        if (self.syntax) |_| self.syntax_refresh_full = true;
    }

    pub fn dump_current_line(self: *Self, _: Context) Result {
        const root = self.buf_root() catch return;
        const primary = self.get_primary();
        const tree = root.debug_render_chunks(self.allocator, primary.cursor.row, self.metrics) catch |e|
            return self.logger.print("line {d}: {any}", .{ primary.cursor.row, e });
        defer self.allocator.free(tree);
        self.logger.print("line {d}:{f}", .{ primary.cursor.row, std.ascii.hexEscape(tree, .lower) });
    }
    pub const dump_current_line_meta: Meta = .{ .description = "Debug: dump current line" };

    pub fn dump_current_line_tree(self: *Self, _: Context) Result {
        const root = self.buf_root() catch return;
        const primary = self.get_primary();
        const tree = root.debug_line_render_tree(self.allocator, primary.cursor.row) catch |e|
            return self.logger.print("line {d} ast: {any}", .{ primary.cursor.row, e });
        defer self.allocator.free(tree);
        self.logger.print("line {d} ast:{f}", .{ primary.cursor.row, std.ascii.hexEscape(tree, .lower) });
    }
    pub const dump_current_line_tree_meta: Meta = .{ .description = "Debug: dump current line (tree)" };

    pub fn dump_document_tree(self: *Self, _: Context) Result {
        const syn = self.syntax orelse return error.Stop;
        const tree = syn.tree orelse return error.Stop;
        const ast_ = tree.getRootNode().asSExpressionString();
        defer syntax.Node.freeSExpressionString(ast_);
        var scratch_name: std.Io.Writer.Allocating = .init(self.allocator);
        defer scratch_name.deinit();

        var ast: std.Io.Writer.Allocating = .init(self.allocator);
        defer ast.deinit();
        var iter = ast_;
        var indt: usize = 0;
        while (iter.len > 0) : (iter = iter[1..]) {
            const char = iter[0];
            switch (char) {
                '(' => {
                    if (indt > 0) {
                        try ast.writer.writeByte('\n');
                        for (0..indt) |_| try ast.writer.writeAll("  ");
                    }
                    indt += 1;
                    try ast.writer.writeByte(char);
                },
                ')' => {
                    indt -= 1;
                    try ast.writer.writeByte(char);
                },
                ' ' => {
                    if (iter.len > 1 and iter[1] == '(')
                        continue;
                    try ast.writer.writeByte(char);
                },
                else => try ast.writer.writeByte(char),
            }
        }

        try if (self.file_path) |file_path|
            scratch_name.writer.print("*ast: {s}*", .{file_path})
        else
            scratch_name.writer.print("*ast*", .{});
        try command.executeName("create_scratch_buffer", command.fmt(.{ scratch_name.written(), ast.written(), "scheme" }));
    }
    pub const dump_document_tree_meta: Meta = .{ .description = "Debug: dump current document tree" };

    pub fn undo(self: *Self, ctx: Context) Result {
        try self.restore_undo(ctx);
        self.clamp(ctx.now);
    }
    pub const undo_meta: Meta = .{ .description = "Undo" };

    pub fn redo(self: *Self, ctx: Context) Result {
        try self.restore_redo(ctx.now);
        self.clamp(ctx.now);
    }
    pub const redo_meta: Meta = .{ .description = "Redo" };

    pub fn open_buffer_from_file(self: *Self, ctx: Context) Result {
        const frame = tracy.initZone(@src(), .{ .name = "open_buffer_from_file" });
        defer frame.deinit();
        var file_path: []const u8 = undefined;
        if (ctx.args.match(.{tp.extract(&file_path)}) catch false) {
            try self.open(file_path, ctx.now);
            if (tui.config().follow_cursor_on_buffer_switch)
                self.clamp(ctx.now);
        } else return error.InvalidOpenBufferFromFileArgument;
    }
    pub const open_buffer_from_file_meta: Meta = .{ .arguments = &.{.string} };

    pub fn open_scratch_buffer(self: *Self, ctx: Context) Result {
        var file_path: []const u8 = undefined;
        var content: []const u8 = undefined;
        var file_type: []const u8 = undefined;
        if (ctx.args.match(.{ tp.extract(&file_path), tp.extract(&content), tp.extract(&file_type) }) catch false) {
            try self.open_scratch(file_path, content, file_type, ctx.now);
            self.clamp(ctx.now);
        } else if (ctx.args.match(.{ tp.extract(&file_path), tp.extract(&content) }) catch false) {
            try self.open_scratch(file_path, content, null, ctx.now);
            self.clamp(ctx.now);
        } else if (ctx.args.match(.{tp.extract(&file_path)}) catch false) {
            try self.open_scratch(file_path, "", null, ctx.now);
            self.clamp(ctx.now);
        } else {
            try self.open_scratch("*scratch*", "", null, ctx.now);
            self.clamp(ctx.now);
        }
    }
    pub const open_scratch_buffer_meta: Meta = .{ .arguments = &.{ .string, .string } };

    pub fn reload_file(self: *Self, _: Context) Result {
        if (self.buffer) |buffer| try self.buffer_manager.reload(buffer, .user);
    }
    pub const reload_file_meta: Meta = .{ .description = "Reload file" };

    pub const SaveOption = enum { default, format, no_format };

    pub const ValueSource = enum { config, editorconfig, user };

    const ValueSources = SourcesOf(Values);

    fn SourcesOf(comptime T: type) type {
        const names = @typeInfo(T).@"struct".field_names;
        const default: ValueSource = .config;
        var types: [names.len]type = undefined;
        var attrs: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
        for (&types, &attrs) |*field_type, *attr| {
            field_type.* = ValueSource;
            attr.* = .{ .@"comptime" = false, .@"align" = @alignOf(ValueSource), .default_value_ptr = &default };
        }
        return @Struct(.auto, null, names, &types, &attrs);
    }

    const Values = struct {
        indent_mode: ?IndentMode = null,
        indent_size: ?usize = null,
        tab_width: ?usize = null,
        trim_trailing_whitespace_on_save: ?bool = null,
        final_newline_on_save: ?FinalNewlineMode = null,
        eol_mode: ?Buffer.EolMode = null,
    };

    const EditorConfigValues = struct {
        indent_style: ?IndentStyle = null,
        indent_size: ?usize = null,
        tab_width: ?usize = null,
        end_of_line: ?EndOfLine = null,
        trim_trailing_whitespace: ?bool = null,
        insert_final_newline: ?bool = null,
        const IndentStyle = enum { space, tab };
        const EndOfLine = enum { lf, cr, crlf };
        const IndentSize = union(enum) { tab, size: usize };
    };

    fn ValueType(comptime name: []const u8) type {
        return @typeInfo(@FieldType(Values, name)).optional.child;
    }

    pub fn toggle_auto_save(self: *Self, _: Context) Result {
        const buffer = self.buffer orelse return;
        if (!buffer.is_auto_save())
            buffer.enable_auto_save()
        else
            buffer.disable_auto_save();
        self.send_editor_auto_save(buffer.is_auto_save()) catch {};
        if (buffer.is_auto_save())
            std.log.info("enabled auto save {t}", .{tui.config().auto_save_mode})
        else
            std.log.info("disabled auto save", .{});
        auto_save_buffer(buffer, .on_document_change);
    }
    pub const toggle_auto_save_meta: Meta = .{ .description = "Toggle auto save" };

    pub fn toggle_format_on_save(self: *Self, _: Context) Result {
        self.enable_format_on_save = !self.enable_format_on_save;
        std.log.info("format on save {s}", .{
            if (self.enable_format_on_save) "enabled" else "disabled",
        });
    }
    pub const toggle_format_on_save_meta: Meta = .{ .description = "Toggle format on save" };

    pub fn save_file(self: *Self, ctx: Context) Result {
        return self.save_file_overwrite(ctx, .check);
    }
    pub const save_file_meta: Meta = .{ .description = "Save file" };

    pub fn force_save_file(self: *Self, ctx: Context) Result {
        return self.save_file_overwrite(ctx, .force);
    }
    pub const force_save_file_meta: Meta = .{ .description = "Force save file (overwrite)" };

    fn save_file_overwrite(self: *Self, ctx: Context, overwrite: Buffer.Manager.Overwrite) Result {
        var option: SaveOption = .default;
        var then = false;
        var cmd: []const u8 = undefined;
        var args: cbor.Raw = undefined;
        if (ctx.args.match(.{ tp.extract(&option), "then", .{ tp.extract(&cmd), tp.extract(&args) } }) catch false) {
            then = true;
        } else if (ctx.args.match(.{ "then", .{ tp.extract(&cmd), tp.extract(&args) } }) catch false) {
            then = true;
        } else {
            _ = ctx.args.match(.{tp.extract(&option)}) catch false;
        }

        if ((option == .default and self.enable_format_on_save) or option == .format) if (self.get_formatter()) |_| {
            self.clear_save_after_filter();
            self.need_save_after_filter = .{ .then = if (then) try self.then_message(cmd, args) else null, .overwrite = overwrite };
            const primary = self.get_primary();
            const sel = primary.selection;
            primary.selection = null;
            defer primary.selection = sel;
            try self.format(.empty_from(ctx));
            return;
        };
        const then_msg = if (then) try self.then_message(cmd, args) else null;
        defer if (then_msg) |msg| self.allocator.free(msg.bytes);
        try self.save_overwrite(then_msg, overwrite);
    }

    pub fn save_file_with_formatting(self: *Self, _: Context) Result {
        return self.save_file(Context.fmt(.{"format"}));
    }
    pub const save_file_with_formatting_meta: Meta = .{ .description = "Save file with formatting" };

    pub fn save_file_without_formatting(self: *Self, _: Context) Result {
        return self.save_file(Context.fmt(.{"no_format"}));
    }
    pub const save_file_without_formatting_meta: Meta = .{ .description = "Save file without formatting" };

    pub fn close_editor(self: *Self) Result {
        return self.close();
    }

    pub fn close_file(self: *Self, _: Context) Result {
        const buffer_ = self.buffer;
        if (buffer_) |buffer| if (buffer.file_state == .deleted_on_disk)
            if (tui.mainview()) |mv| return mv.confirm_close_deleted_buffers(&.{buffer}, .save_and_close);
        if (buffer_) |buffer| if (buffer.is_dirty())
            return tp.exit("unsaved changes");
        try self.close();
        if (buffer_) |buffer| {
            buffer_lsp.close(buffer);
            self.buffer_manager.close_buffer(buffer);
        }
    }
    pub const close_file_meta: Meta = .{ .description = "Close file" };

    pub fn close_file_without_saving(self: *Self, ctx: Context) Result {
        const buffer_ = self.buffer;
        if (buffer_) |buffer| {
            buffer.reset_to_last_saved(ctx.now);
            self.buffer_manager.discard_buffer(buffer);
        }
        try self.close();
        if (buffer_) |buffer| {
            buffer_lsp.close(buffer);
            if (buffer.file_state == .deleted_on_disk) {
                project_manager.file_deleted(buffer.get_file_path()) catch {};
                self.buffer_manager.delete_buffer(buffer);
            } else self.buffer_manager.close_buffer(buffer);
        }
    }
    pub const close_file_without_saving_meta: Meta = .{ .description = "Close file without saving" };

    pub fn find_query(self: *Self, ctx: Context) Result {
        var query: []const u8 = undefined;
        var match_type: Match.Type = undefined;
        var find_mode: Buffer.FindMode = .exact;
        if (ctx.args.match(.{tp.extract(&query)}) catch false) {
            try self.find_in_buffer(query, .find, find_mode, ctx);
            self.clamp(ctx.now);
        } else if (ctx.args.match(.{ tp.extract(&query), tp.extract(&match_type) }) catch false) {
            try self.find_in_buffer(query, match_type, find_mode, ctx);
            self.clamp(ctx.now);
        } else if (ctx.args.match(.{ tp.extract(&query), tp.extract(&match_type), tp.extract(&find_mode) }) catch false) {
            try self.find_in_buffer(query, match_type, find_mode, ctx);
            self.clamp(ctx.now);
        } else return error.InvalidFindQueryArgument;
    }
    pub const find_query_meta: Meta = .{ .arguments = &.{.string} };

    pub fn find_word_at_cursor(self: *Self, ctx: Context) Result {
        const query: []const u8 = try self.copy_word_at_cursor(self.allocator);
        defer self.allocator.free(query);
        try self.find_in_buffer(query, .find, self.find_mode orelse .auto, ctx);
    }
    pub const find_word_at_cursor_meta: Meta = .{ .description = "Search for word at cursor" };

    fn find_in(self: *Self, query: []const u8, comptime find_f: ripgrep.FindF, write_buffer: bool) !void {
        const root = try self.buf_root();
        self.cancel_all_matches();
        if (std.mem.indexOfScalar(u8, query, '\n')) |_| return;
        self.logger.print("find:{s}", .{std.fmt.fmtSliceEscapeLower(query)});
        var rg = try find_f(self.allocator, query, "A");
        defer rg.deinit();
        if (write_buffer) {
            var rg_buffer = rg.bufferedWriter();
            try root.store(rg_buffer.writer());
            try rg_buffer.flush();
        }
    }

    pub fn push_find_history(self: *Self, query: []const u8) void {
        if (query.len == 0) return;
        const history = if (self.find_history) |*hist| hist else ret: {
            self.find_history = .empty;
            break :ret &self.find_history.?;
        };
        for (history.items, 0..) |entry, i|
            if (std.mem.eql(u8, entry, query))
                self.allocator.free(history.orderedRemove(i));
        const new = self.allocator.dupe(u8, query) catch return;
        (history.addOne(self.allocator) catch return).* = new;
    }

    pub fn set_last_find_query(self: *Self, query: []const u8, match_type: Match.Type, find_mode: Buffer.FindMode) void {
        self.last_find_query_match_type = match_type;
        self.last_find_query_find_mode = find_mode;
        if (self.last_find_query) |last| {
            if (!std.mem.eql(u8, query, last)) {
                self.allocator.free(last);
                self.last_find_query = self.allocator.dupe(u8, query) catch return;
            }
        } else self.last_find_query = self.allocator.dupe(u8, query) catch return;
    }

    pub fn find_in_buffer(self: *Self, query: []const u8, match_type: Match.Type, find_mode: Buffer.FindMode, ctx: Context) !void {
        self.set_last_find_query(query, match_type, find_mode);
        self.match_type = match_type;
        return self.find_in_buffer_sync(query, find_mode, ctx);
    }

    fn find_in_buffer_sync(self: *Self, query: []const u8, mode: Buffer.FindMode, ctx: Context) !void {
        const FindCtx = struct {
            matches: usize = 0,
            self: *Self,
            fn cb(find_ctx_: *anyopaque, begin_row: usize, begin_col: usize, end_row: usize, end_col: usize) error{Stop}!void {
                const find_ctx = @as(*@This(), @ptrCast(@alignCast(find_ctx_)));
                find_ctx.matches += 1;
                find_ctx.self.add_match_internal(begin_row, begin_col, end_row, end_col);
                if (find_ctx.matches >= max_matches)
                    return error.Stop;
            }
        };
        const buf = self.buffer orelse return error.Stop;
        defer self.add_match_done(ctx);
        var find_ctx: FindCtx = .{ .self = self };
        self.init_matches_update();
        try buf.find_all_ranges(query, &find_ctx, FindCtx.cb, mode, self.allocator);
    }

    pub fn find_in_buffer_ext(self: *Self, query: []const u8) !void {
        return self.find_in(query, ripgrep.find_in_stdin, true);
    }

    pub fn add_match(self: *Self, m: tp.message) !void {
        var begin_line: usize = undefined;
        var begin_pos: usize = undefined;
        var end_line: usize = undefined;
        var end_pos: usize = undefined;
        var batch_cbor: []const u8 = undefined;
        if (try m.match(.{ "A", "done", self.match_token })) {
            self.add_match_done(.empty());
        } else if (try m.match(.{ tp.any, "batch", self.match_token, tp.extract_cbor(&batch_cbor) })) {
            try self.add_match_batch(batch_cbor);
        } else if (try m.match(.{ tp.any, self.match_token, tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos) })) {
            self.add_match_internal(begin_line, begin_pos, end_line, end_pos);
        } else if (try m.match(.{ tp.any, tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos) })) {
            self.add_match_internal(begin_line, begin_pos, end_line, end_pos);
        }
    }

    pub fn add_match_batch(self: *Self, cb: []const u8) !void {
        var iter = cb;
        var begin_line: usize = undefined;
        var begin_pos: usize = undefined;
        var end_line: usize = undefined;
        var end_pos: usize = undefined;
        var len = try cbor.decodeArrayHeader(&iter);
        while (len > 0) : (len -= 1)
            if (try cbor.matchValue(&iter, .{ tp.extract(&begin_line), tp.extract(&begin_pos), tp.extract(&end_line), tp.extract(&end_pos) })) {
                self.add_match_internal(begin_line, begin_pos, end_line, end_pos);
            } else return;
    }

    fn add_match_done(self: *Self, ctx: Context) void {
        if (self.matches.items.len > 0) {
            if (self.find_operation) |op| {
                self.find_operation = null;
                switch (op) {
                    .goto_next_match => self.goto_next_match(.empty_from(ctx)) catch {},
                    .goto_prev_match => self.goto_prev_match(.empty_from(ctx)) catch {},
                }
                return;
            }
        }
        self.match_done_token = self.match_token;
        self.need_render();
    }

    fn add_match_internal(self: *Self, begin_line: usize, begin_pos: usize, end_line: usize, end_pos: usize) void {
        const root = self.buf_root() catch return;
        const begin: Cursor = .{ .row = begin_line - 1, .col = begin_pos };
        const end: Cursor = .{ .row = end_line - 1, .col = end_pos };
        var match: Match = .{
            .begin = begin.from_pos(root, self.metrics),
            .end = end.from_pos(root, self.metrics),
        };
        if (match.end.eql(self.get_primary().cursor))
            match.has_selection = true;
        (self.matches.addOne(self.allocator) catch return).* = match;
    }

    fn add_match_from_selection(self: *Self, sel: Selection) void {
        var match: Match = Match.from_selection(sel);
        if (match.end.eql(self.get_primary().cursor))
            match.has_selection = true;
        (self.matches.addOne(self.allocator) catch return).* = match;
    }

    pub fn match_at_cursor(self: *const Self, cursor: Cursor) ?*Match {
        for (self.matches.items) |*match_| if (match_.*) |*match| {
            if (cursor.within(match.to_selection()) or cursor.eql(match.end))
                return match;
        };
        return null;
    }

    pub fn find_selection_match(self: *const Self, sel: Selection) ?*Match {
        for (self.matches.items) |*match_| if (match_.*) |*match| {
            if (match.to_selection().eql(sel))
                return match;
        };
        return null;
    }

    fn scan_first_match(self: *const Self) ?*Match {
        for (self.matches.items) |*match_| if (match_.*) |*match| {
            if (match.has_selection) continue;
            return match;
        };
        return null;
    }

    fn scan_next_match(self: *const Self, cursor: Cursor) ?*Match {
        const row = cursor.row;
        const col = cursor.col;
        for (self.matches.items) |*match_| if (match_.*) |*match| {
            if (match.has_selection) continue;
            switch (tui.get_selection_style()) {
                .normal => if (cursor.within(match.to_selection())) return match,
                .inclusive => {},
            }
            if (row < match.begin.row or (row == match.begin.row and col < match.begin.col)) return match;
        };
        return null;
    }

    fn get_next_match(self: *const Self, cursor: Cursor) ?*Match {
        if (self.scan_next_match(cursor)) |match| return match;
        var cursor_ = cursor;
        cursor_.move_buffer_begin();
        return self.scan_first_match();
    }

    fn scan_prev_match(self: *const Self, cursor: Cursor) ?*Match {
        const row = cursor.row;
        const col = cursor.col;
        const count = self.matches.items.len;
        for (0..count) |i| {
            const match = if (self.matches.items[count - 1 - i]) |*m| m else continue;
            if (match.has_selection) continue;
            if (cursor.eql(match.end)) return match;
            if (row > match.end.row or (row == match.end.row and col > match.end.col)) return match;
        }
        return null;
    }

    fn get_prev_match(self: *const Self, cursor: Cursor) ?*Match {
        if (self.scan_prev_match(cursor)) |match| return match;
        const root = self.buf_root() catch return null;
        var cursor_ = cursor;
        cursor_.move_buffer_end(root, self.metrics);
        return self.scan_prev_match(cursor_);
    }

    pub fn move_cursor_next_match(self: *Self, ctx: Context) Result {
        const primary = self.get_primary();
        if (self.get_next_match(primary.cursor)) |match| {
            const root = self.buf_root() catch return;
            if (primary.selection) |sel| if (self.find_selection_match(sel)) |match_| {
                match_.has_selection = false;
            };
            primary.selection = match.to_selection();
            match.has_selection = true;
            primary.cursor.move_to(root, match.end.row, match.end.col, self.metrics) catch return;
            self.clamp(ctx.now);
        }
    }
    pub const move_cursor_next_match_meta: Meta = .{ .description = "Move cursor to next highlighted match" };

    pub fn repeat_last_find(self: *Self, not_a_command: ?void, ctx: Context) Result {
        _ = not_a_command;
        if (self.last_find_query) |last| {
            self.find_operation = .goto_next_match;
            try self.find_in_buffer(
                last,
                self.last_find_query_match_type,
                self.last_find_query_find_mode,
                ctx,
            );
        }
    }

    pub fn goto_next_match(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        if (self.matches.items.len == 0) {
            try self.repeat_last_find(null, ctx);
        }
        try self.move_cursor_next_match(ctx);
        try self.send_editor_jump_destination();
    }
    pub const goto_next_match_meta: Meta = .{ .description = "Go to next highlighted match" };

    pub fn move_cursor_prev_match(self: *Self, ctx: Context) Result {
        const primary = self.get_primary();
        if (self.get_prev_match(primary.cursor)) |match| {
            const root = self.buf_root() catch return;
            if (primary.selection) |sel| if (self.find_selection_match(sel)) |match_| {
                match_.has_selection = false;
            };
            primary.selection = match.to_selection();
            primary.selection.?.reverse();
            primary.cursor.move_to(root, match.begin.row, match.begin.col, self.metrics) catch return;
            self.clamp(ctx.now);
        }
    }
    pub const move_cursor_prev_match_meta: Meta = .{ .description = "Move cursor to previous highlighted match" };

    pub fn goto_prev_match(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        if (self.matches.items.len == 0) {
            if (self.last_find_query) |last| {
                self.find_operation = .goto_prev_match;
                try self.find_in_buffer(
                    last,
                    self.last_find_query_match_type,
                    self.last_find_query_find_mode,
                    ctx,
                );
            }
        }
        try self.move_cursor_prev_match(ctx);
        try self.send_editor_jump_destination();
    }
    pub const goto_prev_match_meta: Meta = .{ .description = "Go to previous highlighted match" };

    pub fn goto_next_diagnostic(self: *Self, ctx: Context) Result {
        if (self.diagnostics.items.len == 0) {
            if (command.get_id("goto_next_file")) |id|
                return command.execute(id, "goto_next_file", ctx);
            return;
        }
        self.sort_diagnostics();
        const primary = self.get_primary();
        for (self.diagnostics.items) |*diag| {
            if ((diag.sel.begin.row == primary.cursor.row and diag.sel.begin.col > primary.cursor.col) or diag.sel.begin.row > primary.cursor.row)
                return self.goto_diagnostic(diag, ctx.now);
        }
        return self.goto_diagnostic(&self.diagnostics.items[0], ctx.now);
    }
    pub const goto_next_diagnostic_meta: Meta = .{ .description = "Go to next diagnostic" };

    pub fn goto_prev_diagnostic(self: *Self, ctx: Context) Result {
        if (self.diagnostics.items.len == 0) {
            if (command.get_id("goto_prev_file")) |id|
                return command.execute(id, "goto_prev_file", ctx);
            return;
        }
        self.sort_diagnostics();
        const primary = self.get_primary();
        var i = self.diagnostics.items.len - 1;
        while (true) : (i -= 1) {
            const diag = &self.diagnostics.items[i];
            if ((diag.sel.begin.row == primary.cursor.row and diag.sel.begin.col < primary.cursor.col) or diag.sel.begin.row < primary.cursor.row)
                return self.goto_diagnostic(diag, ctx.now);
            if (i == 0) return self.goto_diagnostic(&self.diagnostics.items[self.diagnostics.items.len - 1], ctx.now);
        }
    }
    pub const goto_prev_diagnostic_meta: Meta = .{ .description = "Go to previous diagnostic" };

    fn goto_diagnostic(self: *Self, diag: *const Diagnostic, now: std.Io.Timestamp) !void {
        const root = self.buf_root() catch return;
        const primary = self.get_primary();
        try self.send_editor_jump_source();
        self.cancel_all_selections();
        try primary.cursor.move_to(root, diag.sel.begin.row, diag.sel.begin.col, self.metrics);
        self.clamp(now);
        self.diagnostic_hover_pending = diag.sel.begin;
        try self.send_editor_jump_destination();
    }

    fn sort_diagnostics(self: *Self) void {
        const less_fn = struct {
            fn less_fn(_: void, lhs: Diagnostic, rhs: Diagnostic) bool {
                return if (lhs.sel.begin.row == rhs.sel.begin.row)
                    lhs.sel.begin.col < rhs.sel.begin.col
                else
                    lhs.sel.begin.row < rhs.sel.begin.row;
            }
        }.less_fn;
        std.mem.sort(Diagnostic, self.diagnostics.items, {}, less_fn);
    }

    const Direction = enum { left, right };
    fn get_change(self: *Self, direction: Direction, cursor: Cursor) error{Stop}!Diff {
        var found: ?Diff = null;
        switch (direction) {
            .left => for (self.changes.items) |change| {
                if (change.line >= cursor.row)
                    break;
                found = change;
            },
            .right => for (self.changes.items) |change| {
                if (change.line > cursor.row) {
                    found = change;
                    break;
                }
            },
        }
        return found orelse error.Stop;
    }

    pub fn goto_change(self: *Self, direction: Direction, now: std.Io.Timestamp) Result {
        const root = self.buf_root() catch return;
        const primary = self.get_primary();

        const dest = self.get_change(direction, primary.cursor) catch {
            std.log.info("no more changes", .{});
            return;
        };
        std.log.info("{t} on line {d}", .{ dest.kind, dest.line + 1 });

        try self.send_editor_jump_source();
        self.cancel_all_selections();
        try primary.cursor.move_to(root, dest.line, 0, self.metrics);
        self.clamp(now);
        try self.send_editor_jump_destination();
    }

    pub fn goto_next_change(self: *Self, ctx: Context) Result {
        return self.goto_change(.right, ctx.now);
    }
    pub const goto_next_change_meta: Meta = .{ .description = "Go to next change" };

    pub fn goto_prev_change(self: *Self, ctx: Context) Result {
        return self.goto_change(.left, ctx.now);
    }
    pub const goto_prev_change_meta: Meta = .{ .description = "Go to previous change" };

    pub fn get_change_at(self: *const Self, row: usize) ?Diff {
        for (self.changes.items) |change| {
            const end = change.line + if (change.kind == .delete) 1 else @max(change.lines, 1);
            if (change.line <= row and row < end) return change;
        }
        return null;
    }

    pub fn show_vcs_change(self: *Self, _: Context) Result {
        const file_path = self.file_path orelse return;
        const change = self.get_change_at(self.get_primary().cursor.row) orelse {
            std.log.info("no change at cursor", .{});
            return;
        };
        try command.executeName("show_vcs_status", command.fmt(.{ file_path, change.line + 1 }));
    }
    pub const show_vcs_change_meta: Meta = .{ .description = "Show change at cursor" };

    pub fn goto_line(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var line: usize = 0;
        if (!try ctx.args.match(.{tp.extract(&line)}))
            return error.InvalidGotoLineArgument;
        const root = self.buf_root() catch return;
        self.cancel_all_selections();
        const primary = self.get_primary();
        try primary.cursor.move_to(root, @intCast(if (line < 1) 0 else line - 1), primary.cursor.col, self.metrics);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const goto_line_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn select_to_line(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = self.buf_root() catch return;
        self.with_selections_const_arg(root, move_cursor_to_line, ctx) catch {};
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_to_line_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn goto_line_vim(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var line: usize = 0;
        _ = ctx.args.match(.{tp.extract(&line)}) catch false;
        const root = self.buf_root() catch return;
        const primary = self.get_primary();
        try primary.cursor.move_to(root, @intCast(if (line < 1) 0 else line - 1), primary.cursor.col, self.metrics);
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const goto_line_vim_meta: Meta = .{ .description = "Go to line (vim)", .arguments = &.{.integer} };

    pub fn select_to_line_vim(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        const root = self.buf_root() catch return;
        self.with_selections_const_arg(root, move_cursor_to_line_vim, ctx) catch {};
        self.clamp(ctx.now);
        try self.send_editor_jump_destination();
    }
    pub const select_to_line_vim_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn goto_column(self: *Self, ctx: Context) Result {
        const root = self.buf_root() catch return;
        const primary = self.get_primary();
        var dest = primary.cursor;
        if (!try ctx.args.match(.{tp.extract(&dest.col)}))
            return error.InvalidGotoColumnArgument;
        dest.col -|= 1;
        dest = dest.from_pos(root, self.metrics);
        try primary.cursor.move_to(root, dest.row, dest.col, self.metrics);
        self.clamp(ctx.now);
    }
    pub const goto_column_meta: Meta = .{ .arguments = &.{.integer} };

    pub fn goto_line_and_column(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var dest: Cursor = .{};
        var have_sel: bool = false;
        var sel: Selection = .{};
        var pos_type: PosType = .column;
        if (try ctx.args.match(.{
            tp.extract(&dest.row),
            tp.extract(&dest.col),
        })) {
            // self.logger.print("goto: l:{d} c:{d}", .{ dest.row, dest.col });
        } else if (try ctx.args.match(.{
            tp.extract(&dest.row),
            tp.extract(&dest.col),
            tp.extract(&pos_type),
        })) {
            // self.logger.print("goto: l:{d} c:{d}", .{ dest.row, dest.col });
        } else if (try ctx.args.match(.{
            tp.extract(&dest.row),
            tp.extract(&dest.col),
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
        })) {
            // self.logger.print("goto: l:{d} c:{d} {any}", .{ dest.row, dest.col, sel });
            have_sel = true;
        } else if (try ctx.args.match(.{
            tp.extract(&dest.row),
            tp.extract(&dest.col),
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
            tp.extract(&pos_type),
        })) {
            // self.logger.print("goto: l:{d} c:{d} {any} {}", .{ dest.row, dest.col, sel, pos_type });
            have_sel = true;
        } else return error.InvalidGotoLineAndColumnArgument;
        self.cancel_all_selections();
        const root = self.buf_root() catch return;
        if (pos_type == .byte) {
            dest.row -|= 1;
            dest.col -|= 1;
            dest = dest.from_pos(root, self.metrics);
            dest.row += 1;
            dest.col += 1;
            if (have_sel)
                sel = sel.from_pos(root, self.metrics);
            // self.logger.print("goto_byte_pos: l:{d} c:{d} {any} {}", .{ dest.row, dest.col, sel, pos_type });
        }
        const primary = self.get_primary();
        try primary.cursor.move_to(
            root,
            dest.row -| 1,
            dest.col -| 1,
            self.metrics,
        );
        if (have_sel) primary.selection = sel;
        if (self.view.is_visible(&primary.cursor))
            self.clamp(ctx.now)
        else
            try self.scroll_view_center(.empty_from(ctx));
        try self.send_editor_jump_destination();
        self.need_render();
    }
    pub const goto_line_and_column_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn focus_on_range(self: *Self, ctx: Context) Result {
        var sel: Selection = .{};
        if (!try ctx.args.match(.{
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
        })) return error.InvalidFocusOnRangeArgument;

        self.cancel_all_matches();
        self.add_match_internal(sel.begin.row + 1, sel.begin.col, sel.end.row + 1, sel.end.col);
        self.scroll_rows_to_center(sel.begin.row, sel.end.row, ctx.now);
    }
    pub const focus_on_range_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer, .integer } };

    fn scroll_rows_to_center(self: *Self, first_row: usize, last_row: usize, now: std.Io.Timestamp) void {
        const range_height = last_row -| first_row + 1;
        const view_height = self.view.rows;
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        const offset = if (range_height > view_height - @min(view_height, scroll_cursor_min_border_distance * 2))
            scroll_cursor_min_border_distance
        else
            (view_height / 2) - (range_height / 2);
        self.update_scroll_dest_abs(first_row -| offset, now);
    }

    pub fn focus_on_lines(self: *Self, ctx: Context) Result {
        var first: usize = 0;
        var last: usize = 0;
        if (!try ctx.args.match(.{ tp.extract(&first), tp.extract(&last) }) or first == 0 or last < first)
            return error.InvalidFocusOnLinesArgument;
        self.focused_lines = .{ .first = first - 1, .last = last - 1 };
        self.scroll_rows_to_center(first - 1, last - 1, ctx.now);
        self.need_render();
    }
    pub const focus_on_lines_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn clear_focused_lines(self: *Self, _: Context) Result {
        if (self.focused_lines == null) return;
        self.focused_lines = null;
        self.need_render();
    }
    pub const clear_focused_lines_meta: Meta = .{};

    pub fn select_range(self: *Self, ctx: Context) Result {
        var sel: Selection = .{};
        if (!try ctx.args.match(.{
            tp.extract(&sel.begin.row),
            tp.extract(&sel.begin.col),
            tp.extract(&sel.end.row),
            tp.extract(&sel.end.col),
        })) return error.InvalidSelectRangeArgument;

        self.cancel_all_matches();
        self.add_match_internal(sel.begin.row + 1, sel.begin.col, sel.end.row + 1, sel.end.col);
        const primary = self.get_primary();
        primary.selection = sel;
        const cursor = sel.end;
        primary.cursor = cursor;
        const range_height = sel.end.row - sel.begin.row + 1;
        const view_height = self.view.rows;
        const scroll_cursor_min_border_distance = Buffer.View.scroll_cursor_min_border_distance;
        const offset = if (range_height > view_height - @min(view_height, scroll_cursor_min_border_distance * 2))
            scroll_cursor_min_border_distance
        else
            (view_height / 2) - (range_height / 2);
        const row = if (cursor.row > offset)
            cursor.row - offset
        else
            0;
        self.update_scroll_dest_abs(row, ctx.now);
    }
    pub const select_range_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer, .integer } };

    pub fn goto_byte_offset(self: *Self, ctx: Context) Result {
        try self.send_editor_jump_source();
        var offset: usize = 0;
        if (try ctx.args.match(.{
            tp.extract(&offset),
        })) {
            // self.logger.print("goto: byte offset:{d}", .{ offset });
        } else return error.InvalidGotoByteOffsetArgument;
        self.cancel_all_selections();
        const root = self.buf_root() catch return;
        const eol_mode = self.buf_eol_mode() catch return;
        const primary = self.get_primary();
        primary.cursor = root.byte_offset_to_line_and_col(offset, self.metrics, eol_mode);
        if (self.view.is_visible(&primary.cursor))
            self.clamp(ctx.now)
        else
            try self.scroll_view_center(.empty_from(ctx));
        try self.send_editor_jump_destination();
        self.need_render();
    }
    pub const goto_byte_offset_meta: Meta = .{ .arguments = &.{.integer} };

    const PmFunc = fn (source_location: project_manager.SourceLocation) project_manager.Error!void;

    fn pm_with_primary_cursor_pos(self: *Self, func: PmFunc) Result {
        return func(try self.primary_cursor_source_location() orelse return);
    }

    fn primary_cursor_source_location(self: *Self) !?project_manager.SourceLocation {
        const file_path = self.file_path orelse return null;
        const primary = self.get_primary();
        const root = self.buf_root() catch return null;
        const col = try root.get_line_width_to_pos(primary.cursor.row, primary.cursor.col, self.metrics);
        return .{ .src = .{
            .path = file_path,
            .line = primary.cursor.row,
            .column = col,
        } };
    }

    fn pm_with_primary_cursor_pos_alt(self: *Self, func: PmFunc) Result {
        const file_path = self.file_path orelse return;
        const primary = self.get_primary();
        const root = self.buf_root() catch return;
        const col = try root.get_line_width_to_pos(primary.cursor.row, primary.cursor.col, self.metrics);

        const alt_dest: ?file_link.FileDest = if (self.get_file_link_at_cursor(self.allocator, self.get_primary().cursor)) |result| switch (result.@"0") {
            .file => |file| file,
            .dir, .url => blk: {
                result.@"0".deinit(self.allocator);
                break :blk null;
            },
        } else null;
        defer if (alt_dest) |link| self.allocator.free(link.path);

        return func(.{ .src = .{
            .path = file_path,
            .line = primary.cursor.row,
            .column = col,
        }, .alternative_destination = if (alt_dest) |dest| if (tui.probe_link(dest.path) == .text_file) alt_dest else null else null });
    }

    pub fn goto_definition(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos_alt(project_manager.goto_definition);
    }
    pub const goto_definition_meta: Meta = .{ .description = "Language: Go to definition" };

    pub fn goto_declaration(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos_alt(project_manager.goto_declaration);
    }
    pub const goto_declaration_meta: Meta = .{ .description = "Language: Go to declaration" };

    pub fn goto_implementation(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos_alt(project_manager.goto_implementation);
    }
    pub const goto_implementation_meta: Meta = .{ .description = "Language: Go to implementation" };

    pub fn goto_type_definition(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos_alt(project_manager.goto_type_definition);
    }
    pub const goto_type_definition_meta: Meta = .{ .description = "Language: Go to type definition" };

    pub fn references(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos(project_manager.references);
    }
    pub const references_meta: Meta = .{ .description = "Language: Find all references" };

    pub fn completion(self: *Self, ctx: Context) Result {
        const mv = tui.mainview() orelse return;
        const cursor = self.get_primary().cursor;
        if (self.completions_request.is_pending()) |request| {
            if (request.row != cursor.row or request.col != cursor.col)
                self.completions_refresh_pending = true;
            return;
        }
        const source_location = try self.primary_cursor_source_location() orelse return;
        const token = CompletionRequest.next_token(&last_completion_token);
        try self.completions_request.start(self.allocator, token, cursor.row, cursor.col);
        self.start_completions_indicator_timer(token);
        if (tui.config().completion_info_mode == .panel) if (!mv.is_any_panel_view_showing())
            self.clamp_offset(mv.get_panel_height(), ctx.now);
        var trigger_char: []const u8 = "";
        const triggered = (ctx.args.match(.{tp.extract(&trigger_char)}) catch false) and trigger_char.len == 1;
        self.send_provider_requests(mv, token, &source_location, if (triggered) .trigger_character else .invoked, if (triggered) trigger_char[0] else null) catch |e| {
            self.end_completion_request();
            return e;
        };
        self.start_completions_timer(token);
        project_manager.completion(source_location, token) catch |e| {
            self.end_completion_request();
            return e;
        };
    }
    pub const completion_meta: Meta = .{ .description = "Language: Show completions at cursor" };

    pub fn refine_completions(self: *Self) !bool {
        if (!self.completions.has_incomplete()) return false;
        if (self.completions_request.is_pending() != null) {
            self.completions_refine_pending = true;
            return true;
        }
        const mv = tui.mainview() orelse return false;
        const cursor = self.get_primary().cursor;
        const source_location = try self.primary_cursor_source_location() orelse return false;
        const token = CompletionRequest.next_token(&last_completion_token);
        try self.completions_request.start_refine(self.allocator, token, cursor.row, cursor.col, &self.completions);
        self.start_completions_indicator_timer(token);
        self.notify_completion_pending();
        const state = self.completions_request.get(token) orelse return false;
        var ask_lsp = false;
        if (try self.provider_request(token, &source_location, .incomplete, null)) |request| {
            defer self.allocator.free(request.prefix);
            for (state.buckets.items) |*b| if (b.stale) switch (b.source) {
                .lsp => ask_lsp = true,
                .provider => |id| if (!mv.completion_providers.send_request_to(id, &request)) {
                    b.stale = false;
                    b.done = true;
                },
                .pushed => {},
            };
        }
        self.start_completions_timer(token);
        if (ask_lsp) project_manager.completion(source_location, token) catch |e| {
            self.end_completion_request();
            return e;
        };
        return true;
    }

    fn provider_request(self: *Self, token: u32, source_location: *const project_manager.SourceLocation, trigger_kind: CompletionProviders.TriggerKind, trigger_char: ?u8) error{OutOfMemory}!?CompletionProviders.Request {
        const buffer = self.buffer orelse return null;
        const prefix = self.get_selection(self.guest_completion_range(.insert), self.allocator) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Stop => return null,
        };
        return .{
            .token = token,
            .buffer_id = buffer.id,
            .file_path = source_location.src.path,
            .file_type = if (self.file_type) |ft| ft.name else file_type_config.default.name,
            .line = source_location.src.line,
            .character = source_location.src.column,
            .trigger_kind = trigger_kind,
            .trigger_char = trigger_char,
            .prefix = prefix,
        };
    }

    fn send_provider_requests(self: *Self, mv: anytype, token: u32, source_location: *const project_manager.SourceLocation, trigger_kind: CompletionProviders.TriggerKind, trigger_char: ?u8) error{OutOfMemory}!void {
        const providers = &mv.completion_providers;
        if (providers.providers.items.len == 0) return;
        const state = self.completions_request.get(token) orelse return;
        const request = try self.provider_request(token, source_location, trigger_kind, trigger_char) orelse return;
        defer self.allocator.free(request.prefix);
        providers.send_request(&request);
        for (providers.providers.items) |*provider| if (CompletionProviders.wants(provider, &request)) {
            _ = try state.add_bucket(self.allocator, .{ .provider = provider.id });
        };
    }

    fn start_completions_timer(self: *Self, token: u32) void {
        const state = self.completions_request.get(token) orelse return;
        for (state.buckets.items) |b| switch (b.source) {
            .provider => if (!b.done) break,
            else => {},
        } else return;
        self.completions_timer = tp.self_pid().delay_send_cancellable(
            self.allocator,
            "editor.completions_timer",
            CompletionProviders.timeout_us,
            .{ "cmd", "completion_timeout", .{token} },
        ) catch null;
    }

    fn end_completion_request(self: *Self) void {
        self.completions_refine_pending = false;
        self.stop_completions_timer();
        self.stop_completions_indicator_timer();
        defer self.notify_completion_pending();
        const pending = self.completions_request.pending orelse return;
        if (tui.mainview()) |mv| for (pending.state.buckets.items) |b| switch (b.source) {
            .provider => |id| if (!b.done) mv.completion_providers.send_cancel(pending.token, id),
            else => {},
        };
        self.completions_request.deinit(self.allocator);
    }

    fn start_completions_indicator_timer(self: *Self, token: u32) void {
        self.stop_completions_indicator_timer();
        self.completions_indicator_timer = tp.self_pid().delay_send_cancellable(
            self.allocator,
            "editor.completions_indicator_timer",
            completion_indicator_delay_us,
            .{ "cmd", "completion_indicator", .{token} },
        ) catch null;
    }

    fn stop_completions_indicator_timer(self: *Self) void {
        var timer = self.completions_indicator_timer orelse return;
        self.completions_indicator_timer = null;
        timer.cancel() catch {};
        timer.deinit();
    }

    pub fn completion_indicator(self: *Self, token: u32) void {
        self.stop_completions_indicator_timer();
        const pending = if (self.completions_request.pending) |*p| p else return;
        if (pending.token != token) return;
        pending.indicator = .visible;
        self.notify_completion_pending();
    }

    pub fn completion_pending_tags(self: *const Self, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        if (self.completions_request.pending) |pending| if (pending.indicator == .visible) {
            for (pending.state.buckets.items) |b| if (!b.done) {
                if (text.items.len > 0) try text.appendSlice(allocator, "\u{00A0}");
                try text.appendSlice(allocator, b.source.tag());
            };
        };
        return text.toOwnedSlice(allocator);
    }

    fn notify_completion_pending(self: *Self) void {
        const tags = self.completion_pending_tags(self.allocator) catch return;
        defer self.allocator.free(tags);
        if (tags.len == 0 and self.completions_pending_sent == .none) return;
        self.completions_pending_sent = if (tags.len == 0) .none else .tags;
        tp.self_pid().send(.{ "completion_pending", tags }) catch {};
        if (command.get_id("update_completion_pending")) |cmd_id|
            tp.self_pid().send(.{ "cmd", cmd_id, .{} }) catch {};
    }

    fn stop_completions_timer(self: *Self) void {
        var timer = self.completions_timer orelse return;
        self.completions_timer = null;
        timer.cancel() catch {};
        timer.deinit();
    }

    pub fn completion_timeout(self: *Self, token: u32) void {
        self.stop_completions_timer();
        const request = self.completions_request.get(token) orelse return;
        const mv = tui.mainview() orelse return;
        for (request.buckets.items) |*b| switch (b.source) {
            .provider => |id| if (!b.done) {
                b.done = true;
                if (mv.completion_providers.get(id)) |provider|
                    self.logger.print("completion provider '{s}' timed out", .{provider.name});
                mv.completion_providers.send_cancel(token, id);
            },
            else => {},
        };
    }

    pub fn show_symbols(self: *Self, _: Context) Result {
        const file_path = self.file_path orelse return;
        const mv = tui.mainview() orelse return;
        mv.clear_symbols(file_path);
        return project_manager.symbols(file_path);
    }
    pub const show_symbols_meta: Meta = .{ .description = "Language: Show symbols in file" };

    pub fn code_action(self: *Self, ctx: Context) Result {
        var only: []const u8 = "";
        _ = ctx.args.match(.{tp.extract(&only)}) catch false;
        return self.request_code_actions(only, .invoked, .open_menu);
    }
    pub const code_action_meta: Meta = .{ .description = "Language: Code actions", .arguments = &.{.string} };

    pub fn code_action_submenu(self: *Self, _: Context) Result {
        return self.request_code_actions("", .invoked, .fill_submenu);
    }
    pub const code_action_submenu_meta: Meta = .{};

    pub fn quick_fix(self: *Self, _: Context) Result {
        return self.request_code_actions("quickfix", .invoked, .apply_preferred);
    }
    pub const quick_fix_meta: Meta = .{ .description = "Language: Apply preferred quick fix" };

    pub fn apply_code_action(self: *Self, ctx: Context) Result {
        var action: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract_cbor(&action)}))
            return error.InvalidApplyCodeActionArgument;
        return project_manager.apply_code_action(self.file_path orelse return, .{ .bytes = action });
    }
    pub const apply_code_action_meta: Meta = .{ .arguments = &.{.object} };

    fn clear_code_actions(self: *Self) void {
        if (self.code_actions.entries) |entries| self.allocator.free(entries);
        self.code_actions.entries = null;
        self.allocator.free(self.code_actions.only);
        self.code_actions.only = &.{};
    }

    const CodeActionMenu = struct {
        arena: std.heap.ArenaAllocator,
        menu: Menu,

        const Group = struct {
            kind: []const u8,
            items: std.ArrayList(Menu.Item) = .empty,
        };

        // preferred actions first, then quick fixes and actions without a kind, then a submenu per other kind
        fn create(allocator: Allocator, entries: []const u8) !*CodeActionMenu {
            const self = try allocator.create(CodeActionMenu);
            errdefer allocator.destroy(self);
            self.* = .{ .arena = .init(allocator), .menu = .{ .label = "Code actions", .items = &.{} } };
            errdefer self.arena.deinit();
            const arena = self.arena.allocator();

            var items: std.ArrayList(Menu.Item) = .empty;
            var groups: std.ArrayList(Group) = .empty;
            for ([_]enum { preferred, top, grouped }{ .preferred, .top, .grouped }) |pass| {
                var iter = entries;
                var len = try cbor.decodeArrayHeader(&iter);
                while (len > 0) : (len -= 1) {
                    var action: CodeAction = .{};
                    if (!try action.extract(&iter)) return error.InvalidCodeActionEntry;
                    const preferred = action.preference == .preferred and action.disabled_reason.len == 0;
                    const top = action.kind.len == 0 or action.matches("quickfix");
                    const list = switch (pass) {
                        .preferred => if (preferred) &items else continue,
                        .top => if (!preferred and top) &items else continue,
                        .grouped => if (!preferred and !top) blk: {
                            const kind = action.kind[0 .. std.mem.indexOfScalar(u8, action.kind, '.') orelse action.kind.len];
                            for (groups.items) |*group| if (std.mem.eql(u8, group.kind, kind)) break :blk &group.items;
                            (try groups.addOne(arena)).* = .{ .kind = try arena.dupe(u8, kind) };
                            break :blk &groups.items[groups.items.len - 1].items;
                        } else continue,
                    };
                    var args: std.Io.Writer.Allocating = .init(arena);
                    try cbor.writeValue(&args.writer, .{cbor.Raw{ .bytes = action.action }});
                    (try list.addOne(arena)).* = .{ .command = .{
                        .command = "apply_code_action",
                        .args = args.written(),
                        .label = try arena.dupe(u8, action.title),
                        .state = if (action.disabled_reason.len > 0) .{ .disabled = try arena.dupe(u8, action.disabled_reason) } else .enabled,
                    } };
                }
            }

            if (items.items.len == 0 and groups.items.len == 1) {
                items = groups.items[0].items;
            } else {
                if (items.items.len > 0 and groups.items.len > 0) (try items.addOne(arena)).* = .separator;
                for (groups.items) |*group| {
                    const submenu = try arena.create(Menu);
                    const label = try arena.dupe(u8, group.kind);
                    label[0] = std.ascii.toUpper(label[0]);
                    submenu.* = .{ .label = label, .items = group.items.items };
                    (try items.addOne(arena)).* = .{ .submenu = submenu };
                }
            }
            if (items.items.len == 0)
                (try items.addOne(arena)).* = .{ .command = .{ .command = "code_action", .label = "No code actions available", .state = .{ .disabled = "" } } };
            self.menu.items = items.items;
            return self;
        }

        fn destroy(self: *CodeActionMenu, allocator: Allocator) void {
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    fn show_code_action_menu(self: *Self, count: usize) Result {
        const then = self.code_actions.then;
        if (then == .open_menu and count == 0)
            return self.logger.print("no code actions available", .{});
        const menu = try CodeActionMenu.create(self.allocator, self.code_actions.entries orelse return);
        const old = self.code_actions.menu;
        self.code_actions.menu = menu;
        defer if (old) |old_| old_.destroy(self.allocator);
        switch (then) {
            .open_menu => {
                const cursor = self.get_primary_abs() orelse return;
                try tui.open_menu(&menu.menu, .below(.{ .y = @intCast(cursor.row), .x = @intCast(cursor.col) }), null);
            },
            .fill_submenu => if (command.get_id("menu_update")) |_|
                try command.executeName("menu_update", command.fmt(.{ @intFromPtr(&@import("menu/Editor.zig").code_actions), @intFromPtr(&menu.menu) })),
            else => {},
        }
    }

    // tokens of automatic requests have this bit set
    const code_action_indicator_token: u32 = 1 << 31;

    fn primary_selection_or_cursor(self: *const Self) Selection {
        const primary = self.get_primary();
        var sel = primary.selection orelse Selection.from_cursor(&primary.cursor);
        sel.normalize();
        return sel;
    }

    fn send_code_actions_request(self: *Self, root: Buffer.Root, sel: Selection, only: []const u8, trigger: project_manager.CodeActionTrigger, token: u32) Result {
        return project_manager.code_actions(self.file_path orelse return, .{
            sel.begin.row,
            try root.get_line_width_to_pos(sel.begin.row, sel.begin.col, self.metrics),
            sel.end.row,
            try root.get_line_width_to_pos(sel.end.row, sel.end.col, self.metrics),
        }, only, trigger, token);
    }

    fn request_code_actions(self: *Self, only: []const u8, trigger: project_manager.CodeActionTrigger, then: @FieldType(@FieldType(Self, "code_actions"), "then")) Result {
        const root = self.buf_root() catch return;
        const only_ = try self.allocator.dupe(u8, only);
        self.clear_code_actions();
        self.code_actions.only = only_;
        self.code_actions.then = then;
        self.code_actions.token = (self.code_actions.token +% 1) & ~code_action_indicator_token;
        self.code_actions.root = token_from(root);
        return self.send_code_actions_request(root, self.primary_selection_or_cursor(), only, trigger, self.code_actions.token);
    }

    pub fn request_code_action_indicator(self: *Self) Result {
        const ft = self.file_type orelse return;
        if (ft.language_server == null or self.count_cursels() != 1) return;
        const root = self.buf_root() catch return;
        const sel = self.primary_selection_or_cursor();
        const indicator = &self.code_action_indicator;
        const mode = tui.config().code_action_indicator_mode;
        if (mode == .none) return;
        if (indicator.state != .unknown and indicator.root == token_from(root) and indicator.sel.eql(sel) and indicator.mode == mode) return;
        indicator.* = .{
            .token = (indicator.token +% 1) | code_action_indicator_token,
            .root = token_from(root),
            .sel = sel,
            .row = self.get_primary().cursor.row,
            .mode = mode,
            .state = .pending,
        };
        return self.send_code_actions_request(root, sel, "", .automatic, indicator.token);
    }

    fn code_action_indicator_result(self: *Self, token: u32, entries: cbor.Raw) Result {
        const indicator = &self.code_action_indicator;
        if (token != indicator.token) return;
        indicator.state = .none;
        var iter = entries.bytes;
        var len = try cbor.decodeArrayHeader(&iter);
        while (len > 0) : (len -= 1) {
            var action: CodeAction = .{};
            if (!try action.extract(&iter)) return error.InvalidCodeActionEntry;
            if (action.disabled_reason.len != 0) continue;
            switch (indicator.mode) {
                .any => {},
                .quickfix_on_line => if (!action.matches("quickfix") or !try action.on_line(indicator.row)) continue,
                .none => continue,
            }
            indicator.state = .available;
        }
        if (indicator.state == .available) tui.need_render(@src());
    }

    /// the row to mark as having code actions, valid until the buffer or the cursor row changes
    pub fn code_action_indicator_row(self: *const Self) ?usize {
        const indicator = &self.code_action_indicator;
        if (indicator.state != .available) return null;
        if (indicator.mode != tui.config().code_action_indicator_mode) return null;
        if (indicator.root != token_from(self.buf_root() catch return null)) return null;
        const row = self.get_primary().cursor.row;
        return switch (indicator.mode) {
            .any => if (indicator.sel.begin.row <= row and row <= indicator.sel.end.row) row else null,
            .quickfix_on_line => if (row == indicator.row) row else null,
            .none => null,
        };
    }

    const CodeAction = struct {
        title: []const u8 = "",
        kind: []const u8 = "",
        preference: project_manager.CodeActionPreference = .normal,
        disabled_reason: []const u8 = "",
        action: []const u8 = "",
        lines: []const u8 = "",

        fn extract(self: *CodeAction, iter: *[]const u8) !bool {
            return cbor.matchValue(iter, .{
                cbor.extract(&self.title),
                cbor.extract(&self.kind),
                cbor.extract(&self.preference),
                cbor.extract(&self.disabled_reason),
                cbor.extract_cbor(&self.action),
                cbor.extract_cbor(&self.lines),
            });
        }

        fn on_line(self: *const CodeAction, row: usize) !bool {
            var iter = self.lines;
            var len = try cbor.decodeArrayHeader(&iter);
            while (len > 0) : (len -= 1) {
                var first: usize = 0;
                var last: usize = 0;
                if (!try cbor.matchValue(&iter, .{ cbor.extract(&first), cbor.extract(&last) })) return error.InvalidCodeActionEntry;
                if (first <= row and row <= last) return true;
            }
            return false;
        }

        // a kind matches a filter if it is equal to it or below it in the kind hierarchy
        fn matches(self: *const CodeAction, only: []const u8) bool {
            if (only.len == 0) return true;
            if (!std.mem.startsWith(u8, self.kind, only)) return false;
            return self.kind.len == only.len or self.kind[only.len] == '.';
        }
    };

    pub fn code_actions_result(self: *Self, token: u32, entries: cbor.Raw) Result {
        if (token & code_action_indicator_token != 0) return self.code_action_indicator_result(token, entries);
        if (token != self.code_actions.token) return;
        if (token_from(self.buf_root() catch return) != self.code_actions.root) return;

        var matching: std.Io.Writer.Allocating = .init(self.allocator);
        defer matching.deinit();
        var count: usize = 0;
        var preferred: ?CodeAction = null;
        var first_enabled: ?CodeAction = null;
        var enabled: usize = 0;
        var disabled_reason: ?[]const u8 = null;
        var iter = entries.bytes;
        var len = try cbor.decodeArrayHeader(&iter);
        while (len > 0) : (len -= 1) {
            const entry = iter;
            var action: CodeAction = .{};
            if (!try action.extract(&iter)) return error.InvalidCodeActionEntry;
            if (!action.matches(self.code_actions.only)) continue;
            std.log.debug("code action: {s} [{s}] {t} {s}", .{ action.title, action.kind, action.preference, action.disabled_reason });
            try matching.writer.writeAll(entry[0 .. entry.len - iter.len]);
            count += 1;
            if (action.disabled_reason.len > 0) {
                if (disabled_reason == null) disabled_reason = action.disabled_reason;
                continue;
            }
            enabled += 1;
            if (first_enabled == null) first_enabled = action;
            if (preferred == null and action.preference == .preferred) preferred = action;
        }

        var stored: std.Io.Writer.Allocating = .init(self.allocator);
        defer stored.deinit();
        try cbor.writeArrayHeader(&stored.writer, count);
        try stored.writer.writeAll(matching.written());
        if (self.code_actions.entries) |old| self.allocator.free(old);
        self.code_actions.entries = try stored.toOwnedSlice();

        switch (self.code_actions.then) {
            .keep => {},
            .open_menu, .fill_submenu => try self.show_code_action_menu(count),
            .apply_preferred => if (preferred orelse if (enabled == 1) first_enabled else null) |action| {
                self.logger.print("quick fix: {s}", .{action.title});
                try project_manager.apply_code_action(self.file_path orelse return, .{ .bytes = action.action });
            } else if (enabled > 0)
                self.logger.print("no preferred quick fix ({d} available)", .{enabled})
            else if (disabled_reason) |reason|
                self.logger.print("quick fix not available: {s}", .{reason})
            else
                self.logger.print("no quick fix available", .{}),
        }
    }

    pub fn rename_symbol(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos(project_manager.rename_symbol);
    }
    pub const rename_symbol_meta: Meta = .{ .description = "Language: Rename symbol at cursor" };

    pub fn add_cursor_from_selection(self: *Self, sel_: Selection, op: enum { cancel, push }) !void {
        switch (op) {
            .cancel => self.cancel_all_selections(),
            .push => try self.push_cursor(),
        }
        const root = self.buf_root() catch return;
        const sel = sel_.from_pos(root, self.metrics);
        const primary = self.get_primary();
        primary.selection = sel;
        primary.cursor = sel.end;
        self.need_render();
    }

    pub fn add_cursors_from_content_diff(self: *Self, new_content: []const u8) !void {
        const frame = tracy.initZone(@src(), .{ .name = "editor diff syntax" });
        defer frame.deinit();

        const buffer = self.buffer orelse return;
        const root = buffer.root;
        const eol_mode = self.buf_eol_mode() catch return;
        const content = buffer.store_to_string_cached(root, eol_mode);
        var edit_set: std.Io.Writer.Allocating = .init(self.allocator);
        defer edit_set.deinit();
        try EditSet.diff_strings(self.allocator, &edit_set, content, new_content);
        var edits: EditSet.Iterator = try .init(.{ .bytes = edit_set.written() });
        var last: ?EditSet.Edit = null;
        while (try edits.next()) |edit_| {
            var edit = edit_;
            if (edit.begin.order(edit.end) == .eq) continue;
            if (last) |last_| {
                if (last_.end.order(edit.begin) == .eq) edit.begin = last_.begin else try self.push_cursor();
            } else self.cancel_all_selections();
            last = edit;

            const sel = Selection.from_pos(.{
                .begin = .{ .row = edit.begin.row, .col = edit.begin.pos },
                .end = .{ .row = edit.end.row, .col = edit.end.pos },
            }, root, self.metrics);
            const primary = self.get_primary();
            primary.selection = sel;
            primary.cursor = sel.end;
            self.need_render();
        }
    }

    pub fn set_primary_selection_from_cursor(self: *Self, cursor: Cursor) error{OutOfMemory}!void {
        const idx = for (self.cursels.items, 0..) |*cursel_, idx| {
            if (cursel_.*) |*cursel| {
                if (cursel.selection) |sel| if (cursor.within(sel)) break idx;
            }
        } else return;

        const cursels = try self.cursels.toOwnedSlice(self.allocator);
        defer self.allocator.free(cursels);

        for (cursels[idx + 1 ..]) |*cursel_| if (cursel_.*) |*cursel| {
            (try self.cursels.addOne(self.allocator)).* = cursel.*;
        };

        for (cursels[0 .. idx + 1]) |*cursel_| if (cursel_.*) |*cursel| {
            (try self.cursels.addOne(self.allocator)).* = cursel.*;
        };
    }

    pub fn hover(self: *Self, _: Context) Result {
        const shown = self.show_hover_diagnostics(self.get_primary().cursor);
        self.pm_with_primary_cursor_pos(project_manager.hover) catch |e| if (!shown) return e;
    }
    pub const hover_meta: Meta = .{ .description = "Language: Show documentation for symbol (hover)" };

    pub fn hover_info_to_panel(self: *Self, _: Context) Result {
        const layer = self.info_box_layer orelse return;
        const state = self.info_box_state orelse return;
        const info = info_view.from_layer(layer) orelse return;
        const name = try copy_selection(try self.buf_root(), state.range.to_selection(), self.allocator, self.metrics);
        defer self.allocator.free(name);
        const mv = tui.mainview() orelse return;
        try mv.open_info_copy(info, name);
        self.clear_info_box();
    }
    pub const hover_info_to_panel_meta: Meta = .{ .description = "Language: Open the hover info box in a panel" };

    pub fn restart_language_server(self: *Self, _: Context) Result {
        const file_path = self.file_path orelse return;
        project_manager.restart_language_server(file_path) catch |e| {
            self.logger.print("project_manager.restart_language_server failed: {any}", .{e});
        };
    }
    pub const restart_language_server_meta: Meta = .{ .description = "Language: Restart language server" };

    pub fn send_language_server_settings(self: *Self, _: Context) Result {
        const file_type = self.file_type orelse return;
        const language_server = file_type.language_server orelse return;
        if (language_server.len == 0) return;
        project_manager.lsp_settings_changed(language_server[0], .always) catch |e|
            self.logger.print("project_manager.lsp_settings_changed failed: {any}", .{e});
    }
    pub const send_language_server_settings_meta: Meta = .{ .description = "Language: Send settings to language server" };

    pub fn hover_at_abs(self: *Self, y: usize, x: usize) Result {
        const row: usize = self.view.row + y;
        const col: usize = self.view.col + x;
        return self.hover_at(row, col);
    }

    pub fn hover_at(self: *Self, row: usize, col: usize) Result {
        const shown = self.show_hover_diagnostics(.{ .row = row, .col = col });
        const root = self.buf_root() catch return;
        project_manager.hover(.{ .src = .{
            .path = self.file_path orelse return,
            .line = row,
            .column = root.get_line_width_to_pos(row, col, self.metrics) catch return,
        } }) catch |e| if (!shown) return e;
    }

    pub fn add_hover_highlight(self: *Self, match_: Match) void {
        const root = self.buf_root() catch return;
        const match = match_.from_pos(root, self.metrics);
        switch (self.matches.items.len) {
            0 => (self.matches.addOne(self.allocator) catch return).* = match,
            1 => self.matches.items[0] = match,
            else => {},
        }
        self.need_render();
    }

    pub fn highlight_references(self: *Self, _: Context) Result {
        return self.pm_with_primary_cursor_pos(project_manager.highlight_references);
    }
    pub const highlight_references_meta: Meta = .{ .description = "Language: Highlight references" };

    pub fn add_highlight_reference(self: *Self, match_: Match) void {
        if (self.highlight_references_state == .done) {
            self.highlight_references_state = .adding;
            self.highlight_references_pending.clearRetainingCapacity();
        }
        const root = self.buf_root() catch return;
        var match = match_;
        match.begin.row -|= 1;
        match.end.row -|= 1;
        match = match.from_pos(root, self.metrics);
        (self.highlight_references_pending.addOne(self.allocator) catch return).* = match;
    }

    pub fn done_highlight_reference(self: *Self) void {
        self.cancel_all_matches();
        self.match_type = .highlight_references;
        for (self.highlight_references_pending.items) |match|
            (self.matches.addOne(self.allocator) catch return).* = match;
        self.highlight_references_pending.clearRetainingCapacity();
        self.highlight_references_state = .done;
        self.sort_matches();
        tui.need_render(@src());
    }

    pub fn add_diagnostic(
        self: *Self,
        file_path: []const u8,
        source: []const u8,
        code: []const u8,
        message: []const u8,
        severity: i32,
        sel_: Selection,
        rendered: []const u8,
        related: []const u8,
        code_href: []const u8,
    ) Result {
        if (!std.mem.eql(u8, file_path, self.file_path orelse return)) return;

        const root = self.buf_root() catch return;

        (try self.diagnostics.addOne(self.allocator)).* = .{
            .source = try self.allocator.dupe(u8, source),
            .code = try self.allocator.dupe(u8, code),
            .message = try self.allocator.dupe(u8, message),
            .severity = severity,
            .sel = sel_.from_pos(root, self.metrics),
            .rendered = try self.allocator.dupe(u8, rendered),
            .related = try self.allocator.dupe(u8, related),
            .code_href = try self.allocator.dupe(u8, code_href),
        };

        switch (Diagnostic.to_severity(severity)) {
            .Error => self.diag_errors += 1,
            .Warning => self.diag_warnings += 1,
            .Information => self.diag_info += 1,
            .Hint => self.diag_hints += 1,
        }
        self.need_render();
    }

    pub fn clear_diagnostics(self: *Self) void {
        for (self.diagnostics.items) |*d| d.deinit(self.allocator);
        self.diagnostics.clearRetainingCapacity();
        self.diag_errors = 0;
        self.diag_warnings = 0;
        self.diag_info = 0;
        self.diag_hints = 0;
        self.need_render();
    }

    fn get_event_triggers(self: *Self, event: TriggerEvent) *std.ArrayList(TriggerSymbol) {
        return switch (event) {
            .insert => &self.insert_triggers,
            .delete => &self.delete_triggers,
        };
    }

    pub fn is_event_trigger(self: *Self, char: u8, event: TriggerEvent) bool {
        for (self.get_event_triggers(event).items) |item| if (item.char == char) return true;
        return false;
    }

    fn clear_event_triggers(self: *Self) void {
        self.insert_triggers.deinit(self.allocator);
        self.delete_triggers.deinit(self.allocator);
        self.insert_triggers = .empty;
        self.delete_triggers = .empty;
    }

    pub fn update_completion_triggers(self: *Self) void {
        self.clear_event_triggers();
        if (self.file_type) |ft| if (ft.language_server) |ls| if (ls.len > 0) {
            const lsp_arg0 = ls[0];
            const info = (tui.mainview() orelse return).lsp_info.table.get(lsp_arg0) orelse return;
            self.add_completion_triggers(info.trigger_characters.items);
        };
    }

    fn add_default_symbol_triggers(self: *Self) void {
        const chars: []const []const u8 = &.{"."};
        self.add_completion_triggers(chars);
    }

    fn add_completion_triggers(self: *Self, triggers: []const []const u8) void {
        const id = command.get_name_id("completion");
        for (triggers) |char| if (char.len > 0)
            self.add_symbol_trigger(char[0], id, .insert) catch {};
    }

    pub fn add_symbol_trigger(self: *Self, char: u8, command_: command.ID, event: TriggerEvent) error{OutOfMemory}!void {
        for (self.get_event_triggers(event).items) |item| if (item.char == char and item.command == command_) return;
        (try self.get_event_triggers(event).addOne(self.allocator)).* = .{ .char = char, .command = command_ };
    }

    pub fn remove_symbol_trigger(self: *Self, char: u8, command_: command.ID, event: TriggerEvent) bool {
        const triggers = self.get_event_triggers(event);
        for (triggers.items, 0..) |item, i| if (item.char == char and item.command == command_) {
            _ = triggers.orderedRemove(i);
            return true;
        };
        return false;
    }

    pub fn run_triggers(self: *Self, cursel: *const CurSel, char: u8, event: TriggerEvent) void {
        var mode = tui.config().completion_trigger;

        if (mode == .every_keystroke) {
            const update_completion = "update_completion";
            const in_completion = command.get_id(update_completion) != null;
            mode = if (in_completion) .automatic else .every_keystroke;
        }

        switch (mode) {
            .manual => return,
            .every_keystroke => return self.run_triggers_every_keystroke(cursel, char, event),
            .automatic => {},
        }
        switch (char) {
            '\n', '\t', ' ' => return,
            else => {},
        }
        if (!cursel.cursor.eql(self.get_primary().cursor)) return;
        for (self.get_event_triggers(event).items) |item| if (item.char == char) {
            if (command.log_execute)
                self.logger.print("trigger: {t} '{c}' {?s}({d})", .{ event, char, command.get_name(item.command), item.command });
            tp.self_pid().send(.{ "cmd", "run_trigger", .{ item.command, [_]u8{char} } }) catch {};
        };
    }

    pub fn run_triggers_every_keystroke(self: *Self, cursel: *const CurSel, char: u8, event: TriggerEvent) void {
        switch (char) {
            '\n', '\t', ' ' => return,
            else => {},
        }
        if (!cursel.cursor.eql(self.get_primary().cursor)) return;
        for (self.get_event_triggers(event).items) |item| {
            if (command.log_execute)
                self.logger.print("trigger: {t} '{c}' {?s}({d})", .{ event, char, command.get_name(item.command), item.command });
            return tp.self_pid().send(.{ "cmd", "run_trigger", .{ item.command, [_]u8{char} } }) catch {};
        }
    }

    pub fn show_diagnostic_hover(self: *Self, ctx: Context) Result {
        var pos: Cursor = .{};
        if (!try ctx.args.match(.{ tp.extract(&pos.row), tp.extract(&pos.col) }))
            return error.InvalidShowDiagnosticHoverArgument;
        if (self.show_hover_diagnostics(pos)) self.need_render();
    }
    pub const show_diagnostic_hover_meta: Meta = .{ .arguments = &.{ .integer, .integer } };

    pub fn show_info_box(self: *Self, ctx: Context) Result {
        var file_path: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&file_path)}))
            return error.InvalidShowInfoBoxArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse
            self.buffer_manager.get_buffer_for_file(project_manager.normalize_file_path(file_path, &file_path_buf)) orelse
            return error.BufferNotFound;
        const primary = self.get_primary();
        var sel = primary.selection orelse Selection.from_cursor(&primary.cursor);
        sel.normalize();
        try self.set_hover_content(.from_selection(sel), .markdown, buffer.store_to_string_cached(buffer.root, .lf));
        self.need_render();
    }
    pub const show_info_box_meta: Meta = .{ .arguments = &.{.string} };

    pub fn run_trigger(_: *Self, ctx: Context) Result {
        var cmd: command.ID = undefined;
        var trigger_char: []const u8 = undefined;
        if (!try ctx.args.match(.{ tp.extract(&cmd), tp.extract(&trigger_char) }))
            return error.InvalidRunTriggerArgument;
        tp.self_pid().send(.{ "cmd", cmd, .{trigger_char} }) catch {};
    }
    pub const run_trigger_meta: Meta = .{ .arguments = &.{ .integer, .string } };

    pub fn add_completion(self: *Self, token: u32, row: usize, col: usize, is_incomplete: bool, msg: tp.message) Result {
        const request = self.completions_request.get(token) orelse return;
        const bucket = request.bucket(.lsp) orelse return;
        request.row = row;
        request.col = col;
        bucket.refill();
        try bucket.data.appendSlice(self.allocator, msg.buf);
        bucket.is_incomplete = is_incomplete;
    }

    pub fn owns_completion(self: *const Self, token: u32) bool {
        return self.completions_request.owns(token);
    }

    pub fn drop_completion(self: *Self, token: u32) void {
        if (self.completions_request.owns(token)) self.end_completion_request();
    }

    pub fn add_completion_done(self: *Self, token: u32) void {
        const request = self.completions_request.get(token) orelse return;
        const bucket = request.bucket(.lsp) orelse return;
        bucket.refill();
        bucket.done = true;
    }

    pub fn provide_completions(self: *Self, token: u32, id: CompletionProviders.Id, items: cbor.Raw, progress: CompletionProviders.Progress) Result {
        const request = self.completions_request.get(token) orelse return;
        const bucket = request.bucket(.{ .provider = id }) orelse return error.CompletionProviderNotRequested;
        if (bucket.done) return error.CompletionProviderAlreadyFinal;
        bucket.refill();
        bucket.count += try write_completion_items(self.allocator, &bucket.data, token, bucket.source, items, bucket.count, self.file_path orelse "", request.row, request.col);
        bucket.done = progress != .more;
        bucket.is_incomplete = progress == .incomplete;
    }

    pub fn completion_provider_exited(self: *Self, id: CompletionProviders.Id) ?u32 {
        const pending = if (self.completions_request.pending) |*p| p else return null;
        const bucket = pending.state.bucket(.{ .provider = id }) orelse return null;
        bucket.done = true;
        return pending.token;
    }

    pub fn publish_completions(self: *Self, token: u32, ctx: Context) anyerror!bool {
        defer self.notify_completion_pending();
        const completions, const kind = try self.completions_request.publish(self.allocator, token) orelse return false;
        if (!self.completions_request.owns(token)) {
            self.stop_completions_timer();
            self.stop_completions_indicator_timer();
        }
        return self.set_completions(completions, kind, ctx);
    }

    fn set_completions(self: *Self, completions: CompletionState, kind: CompletionUpdate, ctx: Context) anyerror!bool {
        self.cancel_completions_reply();
        self.completions.deinit(self.allocator);
        self.completions = completions;

        if (command.log_execute) {
            var iter = self.completions.iterator();
            var count: usize = 0;
            while (try iter.next()) |_| count += 1;
            self.logger.print("completions: {d}", .{count});
        }

        var open_completions = !self.completions.is_empty();
        const update_completion = "update_completion";
        if (command.get_id(update_completion)) |cmd_id| {
            try tp.self_pid().send(.{ "cmd", cmd_id, .{kind} });
            open_completions = false;
        }

        if (self.completions_request.is_pending() == null) {
            if (self.completions_refresh_pending) {
                self.completions_refresh_pending = false;
                self.completions_refine_pending = false;
                try self.completion(.empty_from(ctx));
            } else if (self.completions_refine_pending) {
                self.completions_refine_pending = false;
                _ = try self.refine_completions();
            }
        }
        return open_completions;
    }

    pub fn completion_accepted(self: *Self, token: u32, item: cbor.Raw, label: []const u8) void {
        switch (CompletionItemSource.of(item)) {
            .provider => |provider| if (tui.mainview()) |mv|
                mv.completion_providers.send_accepted(token, provider.id, provider.index, label),
            .pushed => |index| if (self.completions_reply) |reply| {
                self.completions_reply = null;
                _ = reply.send(.{ "completion", "accepted", index, label });
                _ = reply.send("ok");
            },
            .lsp => {},
        }
        self.cancel_completions_reply();
    }

    pub fn completion_closed(self: *Self) void {
        self.cancel_completions_reply();
        if (self.completions_request.is_shown()) self.end_completion_request();
    }

    fn cancel_completions_reply(self: *Self) void {
        const reply = self.completions_reply orelse return;
        self.completions_reply = null;
        _ = reply.send(.{ "completion", "cancelled" });
        _ = reply.send("ok");
    }

    pub fn show_completions(self: *Self, ctx: Context) Result {
        var items: cbor.Raw = .empty;
        var style: []const u8 = "";
        if (!(try ctx.args.match(.{tp.extract(&items)}) or
            try ctx.args.match(.{ tp.extract(&items), tp.extract(&style) })))
            return error.InvalidShowCompletionsArgument;
        return self.show_pushed_completions(items, try completion_style(style), ctx);
    }
    pub const show_completions_meta: Meta = .{ .arguments = &.{ .array, .string } };

    pub fn show_completions_from_buffer(self: *Self, ctx: Context) Result {
        var file_path: []const u8 = undefined;
        var style: []const u8 = "";
        if (!(try ctx.args.match(.{tp.extract(&file_path)}) or
            try ctx.args.match(.{ tp.extract(&file_path), tp.extract(&style) })))
            return error.InvalidShowCompletionsFromBufferArgument;
        var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const buffer = self.buffer_manager.get_buffer_for_file(file_path) orelse
            self.buffer_manager.get_buffer_for_file(project_manager.normalize_file_path(file_path, &file_path_buf)) orelse
            return error.BufferNotFound;
        const items = try cbor.fromJsonAlloc(self.allocator, buffer.store_to_string_cached(buffer.root, .lf));
        defer self.allocator.free(items);
        return self.show_pushed_completions(.{ .bytes = items }, try completion_style(style), ctx);
    }
    pub const show_completions_from_buffer_meta: Meta = .{ .arguments = &.{ .string, .string } };

    fn completion_style(name: []const u8) error{InvalidCompletionStyle}!?@import("config").CompletionStyle {
        if (name.len == 0) return null;
        return std.meta.stringToEnum(@import("config").CompletionStyle, name) orelse error.InvalidCompletionStyle;
    }

    fn show_pushed_completions(self: *Self, items: cbor.Raw, style: ?@import("config").CompletionStyle, ctx: Context) Result {
        const cursor = self.get_primary().cursor;
        var completions: CompletionState = .{ .row = cursor.row, .col = cursor.col };
        errdefer completions.deinit(self.allocator);
        const bucket = try completions.add_bucket(self.allocator, .pushed);
        bucket.done = true;
        bucket.count = try write_completion_items(self.allocator, &bucket.data, 0, bucket.source, items, 0, self.file_path orelse "", cursor.row, cursor.col);

        self.end_completion_request();
        self.completions_refresh_pending = false;
        const shown = !completions.is_empty();
        const open_overlay = try self.set_completions(completions, .new, ctx);
        if (ctx.reply) |reply| if (shown) {
            self.completions_reply = reply;
            ctx.set_async_response();
        } else {
            _ = reply.send(.{ "completion", "cancelled" });
        };
        if (open_overlay) try @import("mainview.zig").open_completions(style, ctx);
    }

    fn write_completion_items(allocator: std.mem.Allocator, data: *std.ArrayList(u8), token: u32, source: CompletionSource, items: cbor.Raw, first_index: usize, file_path: []const u8, row: usize, col: usize) !usize {
        var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, data);
        defer data.* = writer.toArrayList();
        var iter = items.bytes;
        const count = cbor.decodeArrayHeader(&iter) catch return error.InvalidCompletionItems;
        for (first_index..first_index + count) |index| {
            var item: cbor.Raw = .empty;
            if (!try cbor.matchValue(&iter, cbor.extract(&item))) return error.InvalidCompletionItems;
            var resolve_buf: [32]u8 = undefined;
            const resolve_item: cbor.Raw = .{ .bytes = switch (source) {
                .provider => |id| cbor.fmt(&resolve_buf, .{ id, index }),
                else => cbor.fmt(&resolve_buf, index),
            } };
            var sort_text_buf: [20]u8 = undefined;
            const sort_text = std.fmt.bufPrint(&sort_text_buf, "{d:0>10}", .{index}) catch unreachable;
            try lsp_types.write_completion_item(&writer.writer, token, file_path, row, col, false, item, resolve_item, sort_text);
        }
        return count;
    }

    pub fn select(self: *Self, ctx: Context) Result {
        var sel: Selection = .{};
        if (!try ctx.args.match(.{ tp.extract(&sel.begin.row), tp.extract(&sel.begin.col), tp.extract(&sel.end.row), tp.extract(&sel.end.col) }))
            return error.InvalidSelectArgument;
        self.get_primary().selection = sel;
    }
    pub const select_meta: Meta = .{ .arguments = &.{ .integer, .integer, .integer, .integer } };

    fn get_formatter(self: *Self) ?[]const []const u8 {
        if (self.checked_formatter) return self.formatter;
        self.checked_formatter = true;
        if (self.file_type) |file_type| if (file_type.formatter) |fmtr| if (fmtr.len > 0) if (bin_path.can_execute(self.allocator, fmtr[0])) {
            self.formatter = fmtr;
            return fmtr;
        } else {
            self.logger.print_err("format", "formatter executable '{s}' not found", .{fmtr[0]});
        };
        self.formatter = null;
        return null;
    }

    pub fn format(self: *Self, ctx: Context) Result {
        if (ctx.args.buf.len > 0 and try ctx.args.match(.{ tp.string, tp.more })) {
            try self.filter_cmd(ctx.args);
            return;
        }
        if (self.get_formatter()) |fmtr| {
            var args: std.Io.Writer.Allocating = .init(self.allocator);
            defer args.deinit();
            try cbor.writeArrayHeader(&args.writer, fmtr.len);
            for (fmtr) |arg| try cbor.writeValue(&args.writer, arg);
            try self.filter_cmd(.{ .buf = args.written() });
            return;
        }
        self.logger.print("no formatter", .{});
    }
    pub const format_meta: Meta = .{ .description = "Language: Format file or selection" };

    pub fn filter(self: *Self, ctx: Context) Result {
        if (!try ctx.args.match(.{ tp.string, tp.more }))
            return error.InvalidFilterArgument;
        try self.filter_cmd(ctx.args);
    }
    pub const filter_meta: Meta = .{ .arguments = &.{.string} };

    fn filter_cmd(self: *Self, cmd_: tp.message) !void {
        const expansion = @import("expansion.zig");
        const args = expansion.expand_cbor(self.allocator, .{ .bytes = cmd_.buf }) catch |e| switch (e) {
            error.NotFound => return error.Stop,
            else => |e_| return e_,
        };
        defer self.allocator.free(args.bytes);
        const cmd: tp.message = .{ .buf = args.bytes };
        if (self.filter_) |_| return error.Stop;
        const root = self.buf_root() catch return;
        const buf_a_ = try self.buf_a();
        const primary = self.get_primary();
        var sel: Selection = if (primary.selection) |sel_| sel_ else val: {
            var sel_: Selection = .{};
            try expand_selection_to_all(root, &sel_, self.metrics);
            break :val sel_;
        };
        const reversed = sel.is_reversed();
        sel.normalize();
        var arg0: []const u8 = &.{};
        _ = cmd.match(.{ tp.extract(&arg0), tp.more }) catch {};
        self.filter_ = .{
            .arg0 = try self.allocator.dupe(u8, arg0),
            .before_root = root,
            .work_root = root,
            .begin = sel.begin,
            .pos = .{ .cursor = sel.begin },
            .old_primary = primary.*,
            .old_primary_reversed = reversed,
            .whole_file = if (primary.selection) |_| null else .empty,
        };
        errdefer self.filter_deinit();
        const state = &self.filter_.?;
        var buf: [1024]u8 = undefined;
        const json = try cmd.to_json(&buf);
        std.log.debug("filter: start {s}", .{json});
        var env = try shell.child_env(self.allocator);
        defer if (env) |*e| e.deinit();
        var sp = try tp.subprocess.init_with_env(root_mod.get_io(), self.allocator, cmd, "filter", .pipe, if (env) |*e| e else null);
        defer {
            sp.close() catch {};
            sp.deinit();
        }
        var sp_buf: [tp.subprocess.max_chunk_size]u8 = undefined;
        var writer = sp.writer(&sp_buf);
        try state.before_root.write_range(sel, &writer.interface, null, self.metrics);
        try writer.interface.flush();
        std.log.debug("filter: sent", .{});
        state.work_root = try state.work_root.delete_range(sel, buf_a_, null, self.metrics);
    }

    fn is_filter_running(self: *const Self) bool {
        return self.filter_ != null;
    }

    fn filter_stdout(self: *Self, bytes: []const u8) !void {
        const state = if (self.filter_) |*s| s else return error.Stop;
        errdefer self.filter_deinit();
        const buf_a_ = try self.buf_a();
        if (state.whole_file) |*buf| {
            try buf.appendSlice(self.allocator, bytes);
        } else {
            const cursor = &state.pos.cursor;
            cursor.row, cursor.col, state.work_root = try state.work_root.insert_chars(cursor.row, cursor.col, bytes, buf_a_, self.metrics);
            state.bytes += bytes.len;
            state.chunks += 1;
        }
    }

    fn filter_error(self: *Self, _: std.Io, _: std.Io.Timestamp, bytes: []const u8) !void {
        std.log.err("filter: ERR: {s}", .{bytes});
        if (tui.config().ignore_filter_stderr) return;
        defer self.filter_deinit();
        try self.save_after_filter();
    }

    fn filter_not_found(self: *Self, _: std.Io, _: std.Io.Timestamp) !void {
        defer self.filter_deinit();
        if (self.filter_) |*state|
            std.log.err("executable '{?s}' not found", .{state.arg0});
        try self.save_after_filter();
    }

    fn filter_done(self: *Self, _: std.Io, now: std.Io.Timestamp) !void {
        const state = if (self.filter_) |*s| s else return error.Stop;
        defer self.filter_deinit();
        const b = try self.buf_for_update();
        const buffer = self.buffer orelse return;
        const root = b.root;
        if (state.before_root != root) {
            std.log.err("filter: buffer changed, filter output dropped", .{});
            return self.save_after_filter();
        }
        const primary = self.get_primary();
        if (state.whole_file) |buf| {
            if (buf.items.len == 0) {
                std.log.err("filter: no output from filter", .{});
                return self.save_after_filter();
            }
            const unchanged = std.mem.eql(u8, buffer.store_to_string_cached(root, try self.buf_eol_mode()), buf.items);
            if (unchanged) {
                state.no_changes = true;
            } else {
                self.cancel_all_selections();
                self.cancel_all_matches();
                primary.cursor = state.old_primary.cursor;
                state.work_root = if (try self.filter_edit_set(buffer, root, buf.items)) |edit_set| blk: {
                    defer self.allocator.free(edit_set);
                    state.eol_mode = .lf;
                    break :blk try self.apply_text_edits(root, .{ .bytes = edit_set }, b.allocator);
                } else try b.load_from_string(buf.items, &state.eol_mode, &state.utf8_sanitized);
                state.bytes = buf.items.len;
                state.chunks = 1;
            }
        } else {
            self.cancel_all_selections();
            self.cancel_all_matches();
            const sel = primary.enable_selection(root, self.metrics);
            sel.begin = state.begin;
            sel.end = state.pos.cursor;
            if (state.old_primary_reversed) sel.reverse();
            primary.cursor = sel.end;
        }
        std.log.debug("filter: done (bytes:{d} chunks:{d})", .{ state.bytes, state.chunks });
        if (state.no_changes) {
            std.log.warn("filter: no changes", .{});
        } else {
            try self.update_buf_and_eol_mode(state.work_root, state.eol_mode, state.utf8_sanitized, now);
            primary.cursor.clamp_to_buffer(state.work_root, self.metrics);
            self.reset_syntax();
        }
        self.clamp(now);
        self.need_render();
        try self.save_after_filter();
    }

    fn save_after_filter(self: *Self) !void {
        const info = self.need_save_after_filter orelse return;
        self.need_save_after_filter = null;
        defer if (info.then) |msg| self.allocator.free(msg.bytes);
        try self.save_overwrite(info.then, info.overwrite);
    }

    fn clear_save_after_filter(self: *Self) void {
        const info = self.need_save_after_filter orelse return;
        if (info.then) |msg| self.allocator.free(msg.bytes);
        self.need_save_after_filter = null;
    }

    fn filter_edit_set(self: *Self, buffer: *Buffer, root: Buffer.Root, output: []const u8) !?[]const u8 {
        if (try self.buf_eol_mode() != .lf) return null;
        if (std.mem.indexOfScalar(u8, output, '\r') != null or !std.unicode.utf8ValidateSlice(output)) return null;
        const content = buffer.store_to_string_cached(root, .lf);
        if (EditSet.middle_lines(content, output) > Buffer.max_edit_set_middle_lines) return null;
        var edit_set: std.Io.Writer.Allocating = .init(self.allocator);
        defer edit_set.deinit();
        EditSet.diff_strings(self.allocator, &edit_set, content, output) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return try edit_set.toOwnedSlice();
    }

    fn filter_deinit(self: *Self) void {
        self.clear_save_after_filter();
        const state = if (self.filter_) |*s| s else return;
        if (state.arg0) |arg0| self.allocator.free(arg0);
        if (state.whole_file) |*buf| buf.deinit(self.allocator);
        self.filter_ = null;
    }

    fn reflow_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator, ctx: Context) error{Stop}!Buffer.Root {
        var reflow_width: usize = self.reflow_width orelse tui.config().reflow_width;
        _ = ctx.args.match(.{tp.extract(&reflow_width)}) catch {};
        self.reflow_width = reflow_width;
        var root = root_;
        var sel = cursel.selection orelse return root;
        sel.normalize();
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const cut_text = copy_selection(root, sel, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(cut_text);
        std.log.info("reflow @{d}", .{reflow_width});
        const reflowed = Buffer.reflow(sfa_allocator, cut_text, reflow_width, .unicode, if (self.indent_mode == .tabs) .tabs else .spaces, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(reflowed);
        root = try self.delete_selection(root, cursel, allocator);
        root = self.insert(root, cursel, reflowed, allocator) catch return error.Stop;
        cursel.selection = .{ .begin = sel.begin, .end = cursel.cursor };
        return root;
    }

    pub fn reflow(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        if (!self.has_secondary_cursors()) if (self.get_primary().selection == null)
            try self.select_line_at_cursor(b.root, self.get_primary(), .exclude_eol);
        const root = try self.with_cursels_mut_once_arg(b.root, reflow_cursel, b.allocator, ctx);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const reflow_meta: Meta = .{
        .description = "Reflow selection",
        .arguments = &.{.integer},
    };

    fn get_selection_or_select_word(self: *Self, root: Buffer.Root, cursel: *CurSel) error{Stop}!*Selection {
        if (cursel.selection) |*sel| {
            return sel;
        } else {
            var sel = cursel.enable_selection(root, self.metrics);
            try move_cursor_word_begin(root, &sel.begin, self.metrics);
            try move_cursor_word_end(root, &sel.end, self.metrics);
            return sel;
        }
    }

    fn transform_cursel(
        comptime transform: fn (std.mem.Allocator, []const u8) Buffer.unicode.TransformError![]u8,
        self: *Self,
        root_: Buffer.Root,
        cursel: *CurSel,
        allocator: Allocator,
    ) error{Stop}!Buffer.Root {
        var root = root_;
        const saved = cursel.*;
        const sel = try self.get_selection_or_select_word(root, cursel);
        var sfa_buf: [4096]u8 = undefined;
        var sfa: std.heap.BufferFirstAllocator = .init(&sfa_buf, self.allocator);
        const sfa_allocator = sfa.allocator();
        const cut_text = copy_selection(root, sel.*, sfa_allocator, self.metrics) catch return error.Stop;
        defer sfa_allocator.free(cut_text);
        const transformed = transform(sfa_allocator, cut_text) catch return error.Stop;
        defer sfa_allocator.free(transformed);
        root = try self.delete_selection(root, cursel, allocator);
        root = self.insert(root, cursel, transformed, allocator) catch return error.Stop;
        cursel.* = saved;
        return root;
    }

    fn to_upper_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return transform_cursel(Buffer.unicode.to_upper, self, root_, cursel, allocator);
    }

    pub fn to_upper(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_once(b.root, to_upper_cursel, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const to_upper_meta: Meta = .{ .description = "Convert selection or word to upper case" };

    fn to_lower_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return transform_cursel(Buffer.unicode.to_lower, self, root_, cursel, allocator);
    }

    pub fn to_lower(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_once(b.root, to_lower_cursel, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const to_lower_meta: Meta = .{ .description = "Convert selection or word to lower case" };

    fn switch_case_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        var root = root_;
        var saved = cursel.*;
        const sel = if (cursel.selection) |*sel| sel else ret: {
            var sel = cursel.enable_selection(root, self.metrics);
            move_cursor_right(root, &sel.end, self.metrics) catch return error.Stop;
            saved.cursor = sel.end;
            break :ret sel;
        };
        var range: std.Io.Writer.Allocating = .init(self.allocator);
        defer range.deinit();
        root.write_range(sel.*, &range.writer, null, self.metrics) catch return error.Stop;

        const bytes = range.written();
        const flipped = Buffer.unicode.switch_case(self.allocator, bytes) catch return error.Stop;
        defer self.allocator.free(flipped);

        root = try self.delete_selection(root, cursel, allocator);
        root = self.insert(root, cursel, flipped, allocator) catch return error.Stop;
        cursel.* = saved;
        return root;
    }

    pub fn switch_case(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_once(b.root, switch_case_cursel, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const switch_case_meta: Meta = .{ .description = "Switch the case of selection or character at cursor" };

    fn toggle_case_cursel(self: *Self, root_: Buffer.Root, cursel: *CurSel, allocator: Allocator) error{Stop}!Buffer.Root {
        return transform_cursel(Buffer.unicode.toggle_case, self, root_, cursel, allocator);
    }

    pub fn toggle_case(self: *Self, ctx: Context) Result {
        const b = try self.buf_for_update();
        const root = try self.with_cursels_mut_once(b.root, toggle_case_cursel, b.allocator);
        try self.update_buf(root, ctx.now);
        self.clamp(ctx.now);
    }
    pub const toggle_case_meta: Meta = .{ .description = "Toggle the case of each character in selection or word" };

    pub fn forced_mark_clean(self: *Self, _: Context) Result {
        if (self.buffer) |b| {
            b.mark_clean();
            self.update_event() catch {};
        }
    }
    pub const forced_mark_clean_meta: Meta = .{ .description = "Force current file to be marked as clean" };

    pub fn toggle_eol_mode(self: *Self, _: Context) Result {
        if (self.buffer) |b| {
            self.set_value("eol_mode", switch (b.file_eol_mode) {
                .lf => .crlf,
                .crlf => .lf,
            }, .user);
            self.update_event() catch {};
        }
    }
    pub const toggle_eol_mode_meta: Meta = .{ .description = "Toggle end of line sequence" };

    pub fn toggle_trim_trailing_whitespace_on_save(self: *Self, _: Context) Result {
        self.set_value("trim_trailing_whitespace_on_save", !self.trim_trailing_whitespace_on_save, .user);
        self.logger.print("trim trailing whitespace on save: {s}", .{if (self.trim_trailing_whitespace_on_save) "on" else "off"});
    }
    pub const toggle_trim_trailing_whitespace_on_save_meta: Meta = .{ .description = "Toggle trim trailing whitespace on save" };

    pub fn set_final_newline_on_save(self: *Self, ctx: Context) Result {
        var mode: FinalNewlineMode = undefined;
        if (!(ctx.args.match(.{tp.extract(&mode)}) catch false))
            mode = switch (self.final_newline_on_save) {
                .keep => .insert,
                .insert => .remove,
                .remove => .keep,
            };
        self.set_value("final_newline_on_save", mode, .user);
        self.logger.print("final newline on save: {t}", .{mode});
    }
    pub const set_final_newline_on_save_meta: Meta = .{ .arguments = &.{.string} };

    pub fn toggle_syntax_highlighting(self: *Self, _: Context) Result {
        self.syntax_no_render = !self.syntax_no_render;
        if (self.syntax_no_render) {
            if (self.syntax) |syn| {
                const frame = tracy.initZone(@src(), .{ .name = "editor reset syntax" });
                defer frame.deinit();
                syn.reset();
                self.syntax_last_rendered_root = null;
                self.syntax_refresh_full = true;
                self.syntax_incremental_reparse = false;
            }
        }
        self.logger.print("syntax highlighting {s}", .{if (self.syntax_no_render) "disabled" else "enabled"});
    }
    pub const toggle_syntax_highlighting_meta: Meta = .{ .description = "Toggle syntax highlighting" };

    pub fn toggle_syntax_timing(self: *Self, _: Context) Result {
        self.syntax_report_timing = !self.syntax_report_timing;
    }
    pub const toggle_syntax_timing_meta: Meta = .{ .description = "Toggle tree-sitter timing reports" };

    pub fn set_file_type(self: *Self, ctx: Context) Result {
        var file_type: []const u8 = undefined;
        if (!try ctx.args.match(.{tp.extract(&file_type)}))
            return error.InvalidSetFileTypeArgument;

        if (self.syntax) |syn| syn.destroy();
        self.syntax_job = null;
        self.syntax_last_rendered_root = null;
        self.syntax_refresh_full = true;
        self.syntax_incremental_reparse = false;

        const file_type_config_ = try file_type_config.get(file_type);
        if (self.buffer) |buffer| buffer_lsp.close(buffer);
        self.file_type = file_type_config_;
        self.checked_formatter = false;
        self.formatter = null;

        self.syntax = blk: {
            break :blk if (self.file_type) |ft|
                ft.create_syntax(self.allocator, tui.query_cache()) catch null
            else
                null;
        };
        self.syntax_no_render = tp.env.get().is("no-syntax");
        self.syntax_report_timing = tp.env.get().is("syntax-report-timing");

        const ftn = if (self.file_type) |ft| ft.name else file_type_config.default.name;
        const fti = if (self.file_type) |ft| ft.icon orelse file_type_config.default.icon else file_type_config.default.icon;
        const ftc = if (self.file_type) |ft| ft.color orelse file_type_config.default.color else file_type_config.default.color;
        if (self.buffer) |buffer| {
            buffer.file_type_name = ftn;
            buffer.file_type_icon = fti;
            buffer.file_type_color = ftc;
            buffer_lsp.open(buffer);
        }
        const file_exists = if (self.buffer) |b| b.file_exists else false;
        const auto_save = if (self.buffer) |b| b.is_auto_save() and !b.is_ephemeral() else false;
        try self.send_editor_open(self.file_path orelse "", file_exists, ftn, fti, ftc, auto_save);
        self.logger.print("file type {s}", .{file_type});
    }
    pub const set_file_type_meta: Meta = .{ .arguments = &.{.string} };

    fn buffer_renamed(self: *Self, file_path: []const u8) !void {
        try self.set_file_path(file_path);
        try self.send_focus_events();
    }

    pub fn send_focus_events(self: *Self) !void {
        const ftn = if (self.file_type) |ft| ft.name else file_type_config.default.name;
        const fti = if (self.file_type) |ft| ft.icon orelse file_type_config.default.icon else file_type_config.default.icon;
        const ftc = if (self.file_type) |ft| ft.color orelse file_type_config.default.color else file_type_config.default.color;
        const file_exists = if (self.buffer) |b| b.file_exists else false;
        const auto_save = if (self.buffer) |b| b.is_auto_save() and !b.is_ephemeral() else false;
        try self.send_editor_open(self.file_path orelse "", file_exists, ftn, fti, ftc, auto_save);
        self.last = .{};
    }

    const private = @This();

    // exports for unittests
    pub const test_internal = struct {
        pub const compute_jump_labels = private.compute_jump_labels;
        pub const CompletionRequest = private.CompletionRequest;
        pub const CompletionState = private.CompletionState;
        pub const CompletionItemSource = private.CompletionItemSource;

        pub const CurSelsInserter = struct {
            cursels: []?CurSel,
            metrics: Buffer.Metrics,

            pub fn insert(self: CurSelsInserter, root: Buffer.Root, cursel: *CurSel, s: []const u8, allocator: Allocator) !Buffer.Root {
                const begin = cursel.cursor;
                cursel.cursor.row, cursel.cursor.col, const root_ = try root.insert_chars(begin.row, begin.col, s, allocator, self.metrics);
                cursel.cursor.target = cursel.cursor.col;
                nudge_insert_cursels(self.cursels, .insert(.{ .begin = begin, .end = cursel.cursor }, root, root_, self.metrics), cursel);
                return root_;
            }
        };
    };
};

pub fn create(allocator: Allocator, parent: Plane, buffer_manager: *Buffer.Manager, layer_ids_: LayerIds, now: std.Io.Timestamp) !Widget {
    return EditorWidget.create(allocator, parent, buffer_manager, layer_ids_, now);
}

pub const LayerIds = struct {
    box: ?Layer.Id = null,
    trailing: ?Layer.Id = null,
    text: ?Layer.Id = null,
    gutter: ?Layer.Id = null,
};

/// apply text edits to a buffer that is not shown in any editor
pub fn apply_text_edits_to_buffer(allocator: Allocator, buffer: *Buffer, text_edits: cbor.Raw, metrics: Buffer.Metrics, now: std.Io.Timestamp) !void {
    const old_root = buffer.root;
    const state = buffer.get_meta();
    const state_cursels = if (state) |s| try Editor.state_cursels(s) else null;
    var cursels: CurSel.List = .empty;
    defer cursels.deinit(allocator);
    const root = if (state_cursels) |cursels_cbor| blk: {
        try Editor.extract_cursels(allocator, cursels_cbor, &cursels);
        break :blk Editor.apply_text_edits_nudged(allocator, &cursels, old_root, text_edits, buffer.allocator, metrics);
    } else old_root.apply_edit_set(buffer.allocator, allocator, text_edits, metrics);
    const new_root = root catch |e| {
        log_edit_set_error(buffer.get_file_path(), text_edits, e);
        return e;
    };
    if (new_root == old_root) return;

    if (state_cursels) |cursels_cbor| {
        const s = state.?;
        const prefix = s[0 .. cursels_cbor.ptr - s.ptr];
        const suffix = s[prefix.len + cursels_cbor.len ..];
        var new_state: std.Io.Writer.Allocating = .init(allocator);
        defer new_state.deinit();
        try new_state.writer.writeAll(prefix);
        try Editor.write_cursels(&new_state.writer, cursels.items);
        try new_state.writer.writeAll(suffix);
        try buffer.set_meta(new_state.written());
    }
    try buffer.store_undo(&.{});
    buffer.update(new_root, now);
    try buffer_lsp.sync(buffer);
}

fn log_edit_set_error(file_path: []const u8, edit_set: cbor.Raw, e: anyerror) void {
    if (e != error.ResultMismatch) return;
    const iter = EditSet.Iterator.init(edit_set) catch return;
    std.log.err("{s}: edit set gave the wrong result, the content is unchanged (base {?x}, result {?x})", .{
        file_path,
        iter.tail.base_hash,
        iter.tail.result_hash,
    });
}

pub const EditorWidget = struct {
    plane: Plane,
    parent: Plane,
    layer_ids: LayerIds = .{},
    gutter: ?*editor_gutter = null,
    scrollbar: ?*scrollbar_v = null,
    marks: ?*scrollbar_marks = null,

    editor: Editor,
    commands: Commands = undefined,
    focused: bool = false,

    last_btn: MouseEvent.Button = .none,
    last_btn_time_ms: i64 = 0,
    last_btn_count: usize = 0,
    last_btn_x: c_int = 0,
    last_btn_y: c_int = 0,
    right_click: enum { none, pressed, dragged } = .none,

    hover: bool = false,
    hover_timer: ?tp.Cancellable = null,
    hover_x: c_int = -1,
    hover_y: c_int = -1,
    hover_mouse_event: bool = false,
    hover_active: bool = false,

    const Self = @This();
    const Commands = command.Collection(Editor);

    fn create(allocator: Allocator, parent: Plane, buffer_manager: *Buffer.Manager, layer_ids_: LayerIds, now: std.Io.Timestamp) !Widget {
        const layer = try tui.WidgetLayerBox.create(allocator, parent, .{ .name = "editor.layer", .id = layer_ids_.box });
        layer.z_index = .main;
        errdefer layer.deinit(allocator);
        const container = try WidgetList.createH(allocator, layer.inner_plane(), "editor.container", .dynamic);
        container.trailing_layer_id = layer_ids_.trailing;
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        try self.init(allocator, container.plane, buffer_manager, now);
        self.layer_ids = layer_ids_;
        self.editor.scroll_layer = try ScrollLayer.init(allocator, &self.layer_ids.text);
        self.commands.init_unregistered(&self.editor);
        const editorWidget = Widget.to(self);
        const gutter = try editor_gutter.create(allocator, container.widget(), editorWidget, &self.editor, &self.layer_ids.gutter);
        self.gutter = gutter.dynamic_cast(editor_gutter);
        try container.add(gutter);
        try container.add(editorWidget);
        const marks = try scrollbar_marks.create(allocator, container.plane, &self.editor, EventHandler.bind(self, handle_scrollbar_event));
        self.marks = marks.dynamic_cast(scrollbar_marks);
        try container.add(marks);
        if (tui.config().show_scrollbars) {
            const scrollbar = try scrollbar_v.create(allocator, container.plane, editorWidget, EventHandler.bind(self, handle_scrollbar_event));
            if (scrollbar.dynamic_cast(scrollbar_v)) |sb| {
                sb.precise = true;
                sb.forward_scroll = true;
                sb.menu = &scrollbar_marks.menu;
                self.scrollbar = sb;
            }
            try container.add(scrollbar);
        }
        layer.set(container.widget());
        layer.ctx = self;
        layer.after_submit = after_layer_submit;
        return layer.widget();
    }

    fn after_layer_submit(ctx: ?*anyopaque, handle: Layer.Handle) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        if (self.gutter) |gutter| gutter.submit_content(handle);
        self.editor.submit_content(handle);
    }

    fn init(self: *Self, allocator: Allocator, parent: Plane, buffer_manager: *Buffer.Manager, now: std.Io.Timestamp) !void {
        var n = try Plane.init(&(Widget.Box{}).opts("editor"), parent);
        errdefer n.deinit();

        self.* = .{
            .parent = parent,
            .plane = n,
            .editor = undefined,
        };
        self.editor.init(allocator, n, buffer_manager, now);
        errdefer self.editor.deinit();
        try tui.message_filters().add(MessageFilter.bind(&self.editor, Editor.syntax_job_filter));
        errdefer tui.message_filters().remove_ptr(&self.editor);
        try self.editor.push_cursor();
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.update_hover_timer(.cancel);
        if (self.focused) self.commands.deinit();
        tui.message_filters().remove_ptr(&self.editor);
        self.editor.deinit();
        self.plane.deinit();
        allocator.destroy(self);
    }

    pub fn focus(self: *Self) void {
        self.editor.cursor_focus_override = false;
        if (self.focused) return;
        self.commands.register() catch @panic("editor.commands.register");
        self.focused = true;
        command.executeName("enter_mode_default", .empty()) catch {};
        self.editor.send_focus_events() catch {};
    }

    pub fn unfocus(self: *Self) void {
        command.executeName("completion_overlay_cancel", .empty()) catch {};
        self.editor.cursor_focus_override = false;
        if (self.focused) self.commands.unregister();
        self.focused = false;
        command.executeName("enter_mode_default", .empty()) catch {};
        if (self.editor.buffer) |b| auto_save_buffer(b, .on_focus_change);
    }

    pub fn update(self: *Self) void {
        self.editor.update();
    }

    pub fn walk(self: *Self, ctx: *anyopaque, f: Widget.WalkFn) bool {
        if (self.editor.info_box_layer) |layer| if (layer.widget().walk(ctx, f)) return true;
        return f(ctx, Widget.to(self), .visit);
    }

    pub fn render(self: *Self, theme: *const Widget.Theme) bool {
        const more = self.editor.render(theme, self.focused and tui.is_mainview_focused(), root_mod.get_now());
        if (self.scrollbar) |sb| self.editor.update_scrollbar(sb);
        return more;
    }

    pub fn receive(self: *Self, _: tp.pid_ref, m: tp.message) error{Exit}!bool {
        return self.receive_safe(m) catch |e| return tp.exit_error(e, @errorReturnTrace());
    }

    fn receive_safe(self: *Self, m: tp.message) !bool {
        var mouse_type: MouseEvent.Type = undefined;
        var btn: MouseEvent.Button = undefined;
        var coord: MouseEvent.Coord = undefined;
        var mods: MouseEvent.Modifiers = .{};
        var pos: u32 = 0;
        var bytes: []const u8 = "";
        var whitespace_mode: WhitespaceMode = .none;
        var fraction: f64 = 0;
        var scroll: MouseEvent.Scroll = undefined;

        const io = root_mod.get_io();
        const now = root_mod.get_now();
        if (try m.match(.{ MouseEvent.Type.motion, tp.any, tp.extract(&coord), tp.extract(&mods) })) {
            const cell = coord.to_cell(self.editor.content_geometry());
            const hover_y, const hover_x = .{ cell.row, cell.col };
            const hover_active = tui.mouse_actions(mods).hover;
            const moved = hover_y != self.hover_y or hover_x != self.hover_x;
            if (moved or hover_active != self.hover_active) {
                self.hover_y, self.hover_x = .{ hover_y, hover_x };
                if (hover_active != self.hover_active) {
                    self.hover_active = hover_active;
                    self.apply_mouse_cursor();
                }
                if (hover_active) {
                    // a modifier change without mouse motion only arms hover
                    if (!moved) return true;
                    self.update_hover_timer(.init);
                    self.hover_mouse_event = true;
                    if (hover_y >= 0 and hover_x >= 0)
                        self.editor.update_hover_pos(@intCast(hover_y), @intCast(hover_x))
                    else
                        self.editor.reset_hover_pos();
                } else {
                    self.update_hover_timer(.cancel);
                    self.editor.reset_hover_pos();
                }
            }
        } else if (try m.match(.{ tp.extract(&mouse_type), tp.extract(&btn), tp.extract(&coord), tp.extract(&mods) })) {
            switch (mouse_type) {
                .press, .release => try self.mouse_click_event(mouse_type, btn, coord, mods),
                .drag => try self.mouse_drag_event(mouse_type, btn, coord),
                .motion => {},
            }
        } else if (try m.match(.{ "scroll_to", tp.extract(&pos) })) {
            self.editor.scroll_to(pos, root_mod.get_now());
        } else if (try m.match(.{ "scroll_to_fraction", tp.extract(&fraction) })) {
            self.editor.scroll_to_fraction(fraction);
        } else if (try m.match(.{ "scroll", tp.extract(&scroll) })) {
            return self.receive_scroll(scroll);
        } else if (self.editor.is_filter_running() and try m.match(.{ "filter", "stdout", tp.extract(&bytes) })) {
            self.editor.filter_stdout(bytes) catch {};
        } else if (self.editor.is_filter_running() and try m.match(.{ "filter", "stderr", tp.extract(&bytes) })) {
            try self.editor.filter_error(io, now, bytes);
        } else if (self.editor.is_filter_running() and try m.match(.{ "filter", "term", "error.FileNotFound", 1 })) {
            try self.editor.filter_not_found(io, now);
        } else if (self.editor.is_filter_running() and try m.match(.{ "filter", "term", tp.more })) {
            try self.editor.filter_done(io, now);
        } else if (try m.match(.{ "A", tp.more })) {
            self.editor.add_match(m) catch {};
        } else if (try m.match(.{ "H", tp.extract(&self.hover) })) {
            if (!self.hover) {
                self.editor.reset_hover_pos();
                self.hover_active = false;
                self.update_hover_timer(.cancel);
            }
            self.apply_mouse_cursor();
        } else if (try m.match(.{ "HOVER", @intFromPtr(self) })) {
            self.update_hover_timer(.fired);
            if (self.hover_y >= 0 and self.hover_x >= 0 and self.hover_mouse_event)
                try self.editor.hover_at_abs(@intCast(self.hover_y), @intCast(self.hover_x));
        } else if (try m.match(.{"input_idle"})) {
            for (tui.config().idle_actions) |action| switch (action) {
                .hover => {
                    try self.editor.hover(.{ .io = io, .now = now });
                },
                .code_actions => self.editor.request_code_action_indicator() catch {},
                .highlight_references => {
                    const primary = self.editor.get_primary();
                    switch (self.editor.match_type) {
                        .find, .auto_find => {},
                        .highlight_references, .none => {
                            if (self.editor.cursels.items.len == 1 and primary.selection == null)
                                self.editor.highlight_references(.{ .io = io, .now = now }) catch {};
                        },
                    }
                },
            };
            if (self.editor.buffer) |b| auto_save_buffer(b, .on_input_idle);
            return false;
        } else if (try m.match(.{ "whitespace_mode", tp.extract(&whitespace_mode) })) {
            self.editor.render_whitespace = whitespace_mode;
        } else {
            return false;
        }
        return true;
    }

    fn receive_scroll(self: *Self, e: MouseEvent.Scroll) bool {
        switch (e.source) {
            .finger, .continuous => {},
            .unknown, .wheel => return false,
        }
        if (self.editor.scroll_cell_h() <= 1) return false;
        const scale = tui.scroll_delta_scale();
        if (e.axis == .x) {
            self.editor.scroll_by_px_x(@as(f32, @floatFromInt(e.amount.delta.x)) * scale);
        } else if (tui.mouse_actions(e.mods).alt_scroll) {
            self.editor.scroll_by_px_x(@as(f32, @floatFromInt(e.amount.delta.y)) * scale);
        } else {
            self.editor.scroll_by_px(@as(f32, @floatFromInt(e.amount.delta.y)) * scale);
        }
        return true;
    }

    fn apply_mouse_cursor(self: *Self) void {
        if (self.hover_active)
            tui.rdr().request_mouse_cursor_pointer(self.hover)
        else
            tui.rdr().request_mouse_cursor_text(self.hover);
    }

    fn update_hover_timer(self: *Self, event: enum { init, fired, cancel }) void {
        if (self.hover_timer) |*t| {
            if (event != .fired) t.cancel() catch {};
            t.deinit();
            self.hover_timer = null;
        }
        if (event == .init) {
            self.hover_mouse_event = false;
            const delay_us: u64 = std.time.us_per_ms * tui.config().hover_time_ms;
            self.hover_timer = tp.self_pid().delay_send_cancellable(self.editor.allocator, "editor.hover_timer", delay_us, .{ "HOVER", @intFromPtr(self) }) catch null;
        }
    }

    const Result = command.Result;

    fn mouse_click_event(self: *Self, mouse_type: MouseEvent.Type, btn: MouseEvent.Button, coord: MouseEvent.Coord, mods: MouseEvent.Modifiers) Result {
        if (mouse_type == .release and btn == .right) {
            defer self.right_click = .none;
            if (self.right_click == .pressed) try self.open_context_menu(coord);
            return;
        }
        if (mouse_type != .press) return;
        if (!self.focused or tui.is_keyboard_focused()) switch (btn) {
            .left, .middle, .right => _ = tui.set_focus_by_mouse_event(),
            else => {},
        };
        const ret = (switch (btn) {
            .left => &mouse_click_button1,
            .middle => &mouse_click_button2,
            .right => &mouse_click_button3,
            .wheel_up => &mouse_click_button4,
            .wheel_down => &mouse_click_button5,
            .wheel_right => &mouse_click_button6,
            .wheel_left => &mouse_click_button7,
            .button_8 => &mouse_click_button8, //back
            .button_9 => &mouse_click_button9, //forward
            else => return,
        })(self, coord, tui.mouse_actions(mods));
        self.last_btn = btn;
        self.last_btn_time_ms = root_mod.get_now().toMilliseconds();
        return ret;
    }

    fn mouse_drag_event(self: *Self, mouse_type: MouseEvent.Type, btn: MouseEvent.Button, coord: MouseEvent.Coord) Result {
        if (mouse_type != .drag) return;
        return (switch (btn) {
            .left => &mouse_drag_button1,
            .middle => &mouse_drag_button2,
            .right => &mouse_drag_button3,
            else => return,
        })(self, coord);
    }

    fn mouse_pos_abs(self: *Self, coord: MouseEvent.Coord) struct { c_int, c_int } {
        const geom = self.editor.content_geometry();
        const cell = if (tui.is_cursor_beam())
            coord.to_cell_nearest_x(geom)
        else
            coord.to_cell(geom);
        return .{ cell.row, cell.col };
    }

    fn mouse_click_button1(self: *Self, coord: MouseEvent.Coord, actions: tui.MouseActions) Result {
        const y_, const x_ = self.mouse_pos_abs(coord);
        defer {
            self.last_btn_y = y_;
            self.last_btn_x = x_;
        }
        if (self.last_btn == .left) {
            const click_time_ms = root_mod.get_now().toMilliseconds() - self.last_btn_time_ms;
            if (click_time_ms <= double_click_time_ms and
                self.last_btn_y == y_ and
                self.last_btn_x == x_)
            {
                if (self.last_btn_count == 2) {
                    self.last_btn_count = 3;
                    try self.editor.primary_triple_click(y_, x_);
                    return;
                }
                self.last_btn_count = 2;
                try self.editor.primary_double_click(y_, x_);
                return;
            }
        }
        self.last_btn_count = 1;
        try self.editor.primary_click(y_, x_, actions);
        return;
    }

    fn mouse_drag_button1(self: *Self, coord: MouseEvent.Coord) Result {
        const y_, const x_ = self.mouse_pos_abs(coord);
        self.editor.primary_drag(y_, x_, root_mod.get_now());
    }

    fn mouse_click_button2(self: *Self, coord: MouseEvent.Coord, actions: tui.MouseActions) Result {
        const y_, const x_ = self.mouse_pos_abs(coord);
        try self.editor.tertiary_click(y_, x_, actions);
    }

    fn mouse_drag_button2(_: *Self, _: MouseEvent.Coord) Result {}

    fn mouse_click_button3(self: *Self, _: MouseEvent.Coord, _: tui.MouseActions) Result {
        self.right_click = .pressed;
    }

    fn mouse_drag_button3(self: *Self, coord: MouseEvent.Coord) Result {
        self.right_click = .dragged;
        const y_, const x_ = self.mouse_pos_abs(coord);
        try self.editor.secondary_drag(y_, x_);
    }

    fn open_context_menu(self: *Self, coord: MouseEvent.Coord) Result {
        const y_, const x_ = self.mouse_pos_abs(coord);
        if (!self.editor.is_point_in_any_selection(y_, x_))
            try self.editor.primary_click(y_, x_, .{});
        const menus = @import("menu/Editor.zig");
        const menu = if (self.editor.has_selection()) &menus.selection else &menus.cursor;
        const cell = coord.to_cell(.{ .cell_width = self.plane.cell_x(), .cell_height = self.plane.cell_y() });
        try tui.open_menu(menu, .below(.{ .y = cell.row, .x = cell.col }), null);
    }

    fn handle_scrollbar_event(self: *Self, _: tp.pid_ref, m: tp.message) tp.result {
        var pos: usize = 0;
        var fraction: f64 = 0;
        var scroll: MouseEvent.Scroll = undefined;
        var btn: MouseEvent.Button = .none;
        var mods: MouseEvent.Modifiers = .{};
        if (try m.match(.{ "scroll_to", tp.extract(&pos) })) {
            self.editor.scroll_to(pos, root_mod.get_now());
        } else if (try m.match(.{ "scroll_to_fraction", tp.extract(&fraction) })) {
            self.editor.scroll_to_fraction(fraction);
        } else if (try m.match(.{ "scroll", tp.extract(&scroll) })) {
            if (!self.receive_scroll(scroll)) self.scroll_steps(scroll.amount.step, tui.mouse_actions(scroll.mods));
        } else if (try m.match(.{ MouseEvent.Type.press, tp.extract(&btn), tp.any, tp.extract(&mods) })) {
            const actions = tui.mouse_actions(mods);
            switch (btn) {
                .wheel_up => self.scroll_steps(.{ .x = 0, .y = -1 }, actions),
                .wheel_down => self.scroll_steps(.{ .x = 0, .y = 1 }, actions),
                .wheel_right => self.scroll_steps(.{ .x = -1, .y = 0 }, actions),
                .wheel_left => self.scroll_steps(.{ .x = 1, .y = 0 }, actions),
                else => {},
            }
        }
    }

    fn scroll_steps(self: *Self, steps: MouseEvent.Coord, actions: tui.MouseActions) void {
        const now = root_mod.get_now();
        for (0..@abs(steps.y)) |_| if (steps.y < 0) self.editor.mouse_scroll_up(now, actions) else self.editor.mouse_scroll_down(now, actions);
        for (0..@abs(steps.x)) |_| if (steps.x < 0) self.editor.mouse_scroll_left(actions) else self.editor.mouse_scroll_right(actions);
    }

    fn mouse_click_button4(self: *Self, _: MouseEvent.Coord, actions: tui.MouseActions) Result {
        self.editor.mouse_scroll_up(root_mod.get_now(), actions);
    }

    fn mouse_click_button5(self: *Self, _: MouseEvent.Coord, actions: tui.MouseActions) Result {
        self.editor.mouse_scroll_down(root_mod.get_now(), actions);
    }

    fn mouse_click_button6(self: *Self, _: MouseEvent.Coord, actions: tui.MouseActions) Result {
        self.editor.mouse_scroll_left(actions);
    }

    fn mouse_click_button7(self: *Self, _: MouseEvent.Coord, actions: tui.MouseActions) Result {
        self.editor.mouse_scroll_right(actions);
    }

    fn mouse_click_button8(_: *Self, _: MouseEvent.Coord, _: tui.MouseActions) Result {
        try command.executeName("jump_back", .empty());
    }

    fn mouse_click_button9(_: *Self, _: MouseEvent.Coord, _: tui.MouseActions) Result {
        try command.executeName("jump_forward", .empty());
    }

    pub fn handle_resize(self: *Self, pos: Widget.Box) void {
        self.plane.move_yx(@intCast(pos.y), @intCast(pos.x)) catch return;
        self.plane.resize_simple(@intCast(pos.h), @intCast(pos.w)) catch return;
        self.editor.handle_resize(pos);
        const frame_h: u32 = if (pos.frame.is_set()) @intCast(@max(0, pos.frame.h)) else 0;
        if (self.scrollbar) |sb| sb.frame_h = frame_h;
        if (self.marks) |marks| marks.frame_h = frame_h;
    }

    pub fn subscribe(self: *Self, h: EventHandler) !void {
        self.editor.handlers.add(h) catch {};
    }

    pub fn unsubscribe(self: *Self, h: EventHandler) !void {
        self.editor.handlers.remove(h) catch {};
    }
};

pub const PosToWidthCache = struct {
    allocator: std.mem.Allocator,
    cache: std.ArrayList(usize),
    cached_line: usize = std.math.maxInt(usize),
    cached_root: ?Buffer.Root = null,

    const Self = @This();

    pub fn init(allocator: Allocator) !Self {
        return .{
            .allocator = allocator,
            .cache = try .initCapacity(allocator, 2048),
        };
    }

    pub fn deinit(self: *Self) void {
        self.cache.deinit(self.allocator);
    }

    pub fn from_pos(self: *Self, range: syntax.Range, root: Buffer.Root, metrics: Buffer.Metrics) Selection {
        var sel = Selection.from_range_raw(range);
        if (root != self.cached_root or self.cached_line != sel.begin.row) {
            self.cache.clearRetainingCapacity();
            self.cached_line = sel.begin.row;
            self.cached_root = root;
            root.get_line_width_map(self.cached_line, &self.cache, self.allocator, metrics) catch
                return sel.from_pos(root, metrics);
        }

        sel.begin.col = if (sel.begin.col < self.cache.items.len)
            self.cache.items[sel.begin.col]
        else
            sel.begin.from_pos(root, metrics).col;

        sel.end.col = if (sel.end.row == sel.end.row and sel.end.col < self.cache.items.len)
            self.cache.items[sel.end.col]
        else
            sel.end.from_pos(root, metrics).col;

        return sel;
    }
};

fn ViewMap(T: type, default: T) type {
    return struct {
        rows: usize,
        cols: usize,
        data: []T = &[_]T{},
        fn init(allocator: std.mem.Allocator, rows: usize, cols: usize) !@This() {
            const data = try allocator.alloc(T, rows * cols);
            @memset(data[0 .. rows * cols], default);
            return .{ .rows = rows, .cols = cols, .data = data };
        }
        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(self.data);
        }
        fn set_yx(self: @This(), y: usize, x: usize, value: T) void {
            if (y >= self.rows or x >= self.cols) return;
            self.data[y * self.cols + x] = value;
        }
        fn get_yx(self: @This(), y: usize, x: usize) T {
            if (y >= self.rows or x >= self.cols) return default;
            return self.data[y * self.cols + x];
        }
    };
}

pub fn auto_save_buffer(b: *Buffer, comptime event: @import("config").AutoSaveMode) void {
    const auto_save = switch (tui.config().auto_save_mode) {
        .on_input_idle => comptime switch (event) {
            .on_input_idle, .on_focus_change => true,
            .on_document_change => false,
        },
        .on_document_change => comptime switch (event) {
            .on_document_change => true,
            .on_input_idle, .on_focus_change => false,
        },
        .on_focus_change => comptime switch (event) {
            .on_focus_change => true,
            .on_input_idle, .on_document_change => false,
        },
    };
    if (auto_save and b.is_auto_save() and !b.is_ephemeral() and b.is_dirty() and b.file_state != .changed_on_disk) {
        tp.self_pid().send(.{ "cmd", "save_buffer", .{ b.get_file_path(), "auto_save" } }) catch {};
        std.log.debug("auto save {t} {s}", .{ event, b.get_file_path() });
    }
}
