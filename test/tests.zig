const std = @import("std");
pub const buffer = @import("tests_buffer.zig");
pub const buffer_manager = @import("tests_buffer_manager.zig");
pub const color = @import("tests_color.zig");
pub const completion_providers = @import("tests_completion_providers.zig");
pub const completion_request = @import("tests_completion_request.zig");
pub const file_link = @import("tests_file_link.zig");
pub const helix = @import("tests_helix.zig");
pub const info_box_placement = @import("tests_info_box_placement.zig");
pub const info_history = @import("tests_info_history.zig");
pub const insert_pair = @import("tests_insert_pair.zig");
pub const link_dispatch = @import("tests_link_dispatch.zig");
pub const jump_labels = @import("tests_jump_labels.zig");
pub const lsp = @import("tests_lsp.zig");
pub const mini_buffer = @import("tests_mini_buffer.zig");
pub const project_manager = @import("tests_project_manager.zig");
pub const scroll_animation = @import("tests_scroll_animation.zig");
pub const snippet = @import("tests_snippet.zig");
pub const soft_root = @import("tests_soft_root.zig");
pub const text_manip = @import("tests_text_manip.zig");
pub const vcs_hunks = @import("tests_vcs_hunks.zig");
pub const vim = @import("tests_vim.zig");

test {
    std.testing.refAllDecls(@This());
}
