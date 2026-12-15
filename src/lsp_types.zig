const std = @import("std");
const cbor = @import("cbor");
const EditSet = @import("EditSet");

pub const SymbolKind = enum(u8) {
    None = 0,
    File = 1,
    Module = 2,
    Namespace = 3,
    Package = 4,
    Class = 5,
    Method = 6,
    Property = 7,
    Field = 8,
    Constructor = 9,
    Enum = 10,
    Interface = 11,
    Function = 12,
    Variable = 13,
    Constant = 14,
    String = 15,
    Number = 16,
    Boolean = 17,
    Array = 18,
    Object = 19,
    Key = 20,
    Null = 21,
    EnumMember = 22,
    Struct = 23,
    Event = 24,
    Operator = 25,
    TypeParameter = 26,

    pub fn icon(kind: SymbolKind) []const u8 {
        return switch (kind) {
            .None => " ",
            .File => "",
            .Module => "",
            .Namespace => "",
            .Package => "",
            .Class => "",
            .Method => "",
            .Property => "",
            .Field => "",
            .Constructor => "",
            .Enum => "",
            .Interface => "",
            .Function => "󰊕",
            .Variable => "",
            .Constant => "",
            .String => "",
            .Number => "",
            .Boolean => "",
            .Array => "",
            .Object => "",
            .Key => "",
            .Null => "󰟢",
            .EnumMember => "",
            .Struct => "",
            .Event => "",
            .Operator => "",
            .TypeParameter => "",
        };
    }
};

pub const CompletionItemKind = enum(u8) {
    None = 0,
    Text = 1,
    Method = 2,
    Function = 3,
    Constructor = 4,
    Field = 5,
    Variable = 6,
    Class = 7,
    Interface = 8,
    Module = 9,
    Property = 10,
    Unit = 11,
    Value = 12,
    Enum = 13,
    Keyword = 14,
    Snippet = 15,
    Color = 16,
    File = 17,
    Reference = 18,
    Folder = 19,
    EnumMember = 20,
    Constant = 21,
    Struct = 22,
    Event = 23,
    Operator = 24,
    TypeParameter = 25,

    pub fn icon(kind: CompletionItemKind) []const u8 {
        return switch (kind) {
            .None => " ",
            .Text => "󰊄",
            .Method => "",
            .Function => "󰊕",
            .Constructor => "",
            .Field => "",
            .Variable => "",
            .Class => "",
            .Interface => "",
            .Module => "",
            .Property => "",
            .Unit => "󱔁",
            .Value => "󱔁",
            .Enum => "",
            .Keyword => "",
            .Snippet => "",
            .Color => "",
            .File => "",
            .Reference => "※",
            .Folder => "🗀",
            .EnumMember => "",
            .Constant => "",
            .Struct => "",
            .Event => "",
            .Operator => "",
            .TypeParameter => "",
        };
    }
};

pub const Range = struct { start: Position, end: Position };
pub const RangeError = error{
    InvalidRange,
    InvalidRangeFieldName,
    InvalidRangeField,
} || PositionError || cbor.Error;
pub fn read_range(range: []const u8) RangeError!Range {
    var iter = range;
    var start_pos: ?Position = null;
    var end_pos: ?Position = null;
    var len = try cbor.decodeMapHeader(&iter);
    while (len > 0) : (len -= 1) {
        var field_name: []const u8 = undefined;
        if (!(try cbor.matchString(&iter, &field_name))) return error.InvalidRangeFieldName;
        if (std.mem.eql(u8, field_name, "start")) {
            var position: []const u8 = undefined;
            if (!(try cbor.matchValue(&iter, cbor.extract_cbor(&position)))) return error.InvalidRangeField;
            start_pos = try read_position(position);
        } else if (std.mem.eql(u8, field_name, "end")) {
            var position: []const u8 = undefined;
            if (!(try cbor.matchValue(&iter, cbor.extract_cbor(&position)))) return error.InvalidRangeField;
            end_pos = try read_position(position);
        } else {
            try cbor.skipValue(&iter);
        }
    }
    if (start_pos == null or end_pos == null) return error.InvalidRange;
    return .{ .start = start_pos.?, .end = end_pos.? };
}

pub const Position = struct { line: usize, character: usize };
pub const PositionError = error{
    InvalidPosition,
    InvalidPositionFieldName,
    InvalidPositionField,
} || cbor.Error;
pub fn read_position(position: []const u8) PositionError!Position {
    var iter = position;
    var line: ?usize = 0;
    var character: ?usize = 0;
    var len = try cbor.decodeMapHeader(&iter);
    while (len > 0) : (len -= 1) {
        var field_name: []const u8 = undefined;
        if (!(try cbor.matchString(&iter, &field_name))) return error.InvalidPositionFieldName;
        if (std.mem.eql(u8, field_name, "line")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&line)))) return error.InvalidPositionField;
        } else if (std.mem.eql(u8, field_name, "character")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&character)))) return error.InvalidPositionField;
        } else {
            try cbor.skipValue(&iter);
        }
    }
    if (line == null or character == null) return error.InvalidPosition;
    return .{ .line = line.?, .character = character.? };
}

pub fn invalid_text_edit_field(field: []const u8) error{InvalidTextEditField} {
    std.log.err("invalid text edit field '{s}'", .{field});
    return error.InvalidTextEditField;
}

pub const TextEditError = error{
    InvalidTextEdit,
    InvalidTextEditField,
    InvalidTextEditFieldName,
} || RangeError || cbor.Error;
pub fn read_textEdit(iter: *[]const u8) TextEditError!TextEdit {
    var field_name: []const u8 = undefined;
    var newText: []const u8 = "";
    var insert: ?Range = null;
    var replace: ?Range = null;
    var len_ = cbor.decodeMapHeader(iter) catch return invalid_text_edit_field("textEdit");
    while (len_ > 0) : (len_ -= 1) {
        if (!(try cbor.matchString(iter, &field_name))) return invalid_text_edit_field("textEdit");
        if (std.mem.eql(u8, field_name, "newText")) {
            if (!(try cbor.matchValue(iter, cbor.extract(&newText)))) return invalid_text_edit_field("textEdit.newText");
        } else if (std.mem.eql(u8, field_name, "insert")) {
            var range_: []const u8 = undefined;
            if (!(try cbor.matchValue(iter, cbor.extract_cbor(&range_)))) return invalid_text_edit_field("textEdit.insert");
            insert = try read_range(range_);
        } else if (std.mem.eql(u8, field_name, "replace") or std.mem.eql(u8, field_name, "range")) {
            var range_: []const u8 = undefined;
            if (!(try cbor.matchValue(iter, cbor.extract_cbor(&range_)))) return invalid_text_edit_field("textEdit.replace");
            replace = try read_range(range_);
        } else {
            try cbor.skipValue(iter);
        }
    }
    return .{ .newText = newText, .insert = insert, .replace = replace };
}

pub const TextEdit = struct {
    newText: []const u8 = &.{},
    insert: ?Range = null,
    replace: ?Range = null,
};

/// write an LSP TextEdit[] as an edit set, a server may send the edits in any order
pub fn write_text_edits(writer: *std.Io.Writer, iter: *[]const u8, base_hash: ?EditSet.Hash) (TextEditError || std.Io.Writer.Error)!void {
    const allocator = std.heap.c_allocator;
    var len = cbor.decodeArrayHeader(iter) catch return invalid_text_edit_field("textEdits");
    var edits: std.ArrayList(EditSet.Edit) = try .initCapacity(allocator, len);
    defer edits.deinit(allocator);
    while (len > 0) : (len -= 1) {
        const edit = try read_textEdit(iter);
        const range = edit.replace orelse edit.insert orelse return invalid_text_edit_field("textEdits.range");
        const begin: EditSet.Position = .{ .row = range.start.line, .pos = range.start.character };
        const end: EditSet.Position = .{ .row = range.end.line, .pos = range.end.character };
        edits.appendAssumeCapacity(if (end.order(begin) == .lt)
            .{ .begin = end, .end = begin, .text = edit.newText }
        else
            .{ .begin = begin, .end = end, .text = edit.newText });
    }
    std.mem.sort(EditSet.Edit, edits.items, {}, EditSet.less_than);
    EditSet.write(writer, edits.items, .{ .base_hash = base_hash }) catch |e| return switch (e) {
        error.InvalidEditSet, error.TooManyEdits => error.InvalidTextEdit,
        error.WriteFailed => error.WriteFailed,
    };
}

pub fn write_no_text_edits(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    EditSet.write(writer, &.{}, .{}) catch return error.WriteFailed;
}

pub const CompletionItemError = error{
    InvalidCompletionItem,
    InvalidCompletionItemField,
    InvalidCompletionItemFieldName,
} || TextEditError || cbor.Error || std.Io.Writer.Error;

fn invalid_completion_item_field(field: []const u8) error{InvalidCompletionItemField} {
    std.log.err("invalid completion item field '{s}'", .{field});
    return error.InvalidCompletionItemField;
}

/// Writes an LSP CompletionItem as the arguments of the editor's add_completion message.
/// resolve_item is stored for completionItem/resolve and default_sort_text replaces a missing sortText.
pub fn write_completion_item(writer: *std.Io.Writer, token: u32, file_path: []const u8, row: usize, col: usize, is_incomplete: bool, item: cbor.Raw, resolve_item: cbor.Raw, default_sort_text: []const u8) CompletionItemError!void {
    var label: []const u8 = "";
    var label_detail: []const u8 = "";
    var label_description: []const u8 = "";
    var kind: usize = 0;
    var detail: []const u8 = "";
    var documentation: []const u8 = "";
    var documentation_kind: []const u8 = "";
    var sortText: []const u8 = default_sort_text;
    var insertText: []const u8 = "";
    var insertTextFormat: usize = 0;
    var textEdit: TextEdit = .{};
    var additionalTextEdits: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer additionalTextEdits.deinit();

    var iter = item.bytes;
    var len = cbor.decodeMapHeader(&iter) catch return error.InvalidCompletionItem;
    while (len > 0) : (len -= 1) {
        var field_name: []const u8 = undefined;
        if (!(try cbor.matchString(&iter, &field_name))) {
            const json = cbor.toJsonAlloc(std.heap.c_allocator, iter) catch "(error)";
            defer std.heap.c_allocator.free(json);
            std.log.err("unexpected value in completion item field name: {s}", .{json});
            return error.InvalidCompletionItemFieldName;
        }
        if (std.mem.eql(u8, field_name, "label")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&label)))) return invalid_completion_item_field("label");
        } else if (std.mem.eql(u8, field_name, "labelDetails")) {
            var len_ = cbor.decodeMapHeader(&iter) catch return error.InvalidCompletionItem;
            while (len_ > 0) : (len_ -= 1) {
                if (!(try cbor.matchString(&iter, &field_name))) return invalid_completion_item_field("labelDetails");
                if (std.mem.eql(u8, field_name, "detail")) {
                    if (!(try cbor.matchValue(&iter, cbor.extract(&label_detail)))) return invalid_completion_item_field("labelDetails.detail");
                } else if (std.mem.eql(u8, field_name, "description")) {
                    if (!(try cbor.matchValue(&iter, cbor.extract(&label_description)))) try cbor.skipValue(&iter);
                } else {
                    try cbor.skipValue(&iter);
                }
            }
        } else if (std.mem.eql(u8, field_name, "kind")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&kind)))) return invalid_completion_item_field("kind");
        } else if (std.mem.eql(u8, field_name, "detail")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&detail)))) try cbor.skipValue(&iter);
        } else if (std.mem.eql(u8, field_name, "documentation")) {
            if (try cbor.matchValue(&iter, cbor.null_)) continue;
            if (try cbor.matchValue(&iter, cbor.extract(&documentation))) {
                documentation_kind = "plaintext";
            } else {
                var len_ = cbor.decodeMapHeader(&iter) catch return invalid_completion_item_field("documentation");
                while (len_ > 0) : (len_ -= 1) {
                    if (!(try cbor.matchString(&iter, &field_name))) return invalid_completion_item_field("documentation");
                    if (std.mem.eql(u8, field_name, "kind")) {
                        if (!(try cbor.matchValue(&iter, cbor.extract(&documentation_kind)))) return invalid_completion_item_field("documentation.kind");
                    } else if (std.mem.eql(u8, field_name, "value")) {
                        if (!(try cbor.matchValue(&iter, cbor.extract(&documentation)))) return invalid_completion_item_field("documentation.value");
                    } else {
                        try cbor.skipValue(&iter);
                    }
                }
            }
        } else if (std.mem.eql(u8, field_name, "insertText")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&insertText)))) return invalid_completion_item_field("insertText");
        } else if (std.mem.eql(u8, field_name, "sortText")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&sortText)))) return invalid_completion_item_field("sortText");
        } else if (std.mem.eql(u8, field_name, "insertTextFormat")) {
            if (!(try cbor.matchValue(&iter, cbor.extract(&insertTextFormat)))) return invalid_completion_item_field("insertTextFormat");
        } else if (std.mem.eql(u8, field_name, "textEdit")) {
            textEdit = try read_textEdit(&iter);
        } else if (std.mem.eql(u8, field_name, "additionalTextEdits")) {
            if (try cbor.matchValue(&iter, cbor.null_)) continue;
            additionalTextEdits.clearRetainingCapacity();
            try write_text_edits(&additionalTextEdits.writer, &iter, null);
        } else {
            try cbor.skipValue(&iter);
        }
    }
    if (additionalTextEdits.written().len == 0)
        try write_no_text_edits(&additionalTextEdits.writer);
    const insert = textEdit.insert orelse Range{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } };
    const replace = textEdit.replace orelse Range{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } };
    try cbor.writeValue(writer, .{
        token,
        file_path,
        row,
        col,
        is_incomplete,
        label,
        label_detail,
        label_description,
        kind,
        detail,
        documentation,
        documentation_kind,
        sortText,
        insertText,
        insertTextFormat,
        textEdit.newText,
        if (textEdit.insert == null) null else .{
            insert.start.line,
            insert.start.character,
            insert.end.line,
            insert.end.character,
        },
        if (textEdit.replace == null) null else .{
            replace.start.line,
            replace.start.character,
            replace.end.line,
            replace.end.character,
        },
        cbor.Raw{ .bytes = additionalTextEdits.written() },
        resolve_item,
    });
}
