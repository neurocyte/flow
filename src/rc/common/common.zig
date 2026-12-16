pub const service_name = "flow";
pub const master_name = "master";
pub const slave_name = "slave";
pub const build_version = @embedFile("version");

pub const Track = enum { none, full };
