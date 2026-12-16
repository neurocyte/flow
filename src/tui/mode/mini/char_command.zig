const cbor = @import("cbor");
const command = @import("command");

pub const Type = @import("get_char.zig").Create(@This());
pub const create = Type.create;

pub const ValueType = struct {
    operation_command: []const u8,
    label: []const u8,
};

pub fn start(self: *Type) ValueType {
    var operation_command: []const u8 = "";
    var label: []const u8 = "character";
    _ = self.ctx.args.match(.{ cbor.extract(&operation_command), cbor.extract(&label) }) catch {};
    return .{ .operation_command = operation_command, .label = label };
}

pub fn name(self: *Type) []const u8 {
    return self.value.label;
}

pub fn process_egc(self: *Type, egc: []const u8) command.Result {
    try command.executeName(self.value.operation_command, .fmt(.{egc}));
    try command.executeName("exit_mini_mode", .empty());
}
