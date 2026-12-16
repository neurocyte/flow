const std = @import("std");
const tp = @import("thespian");
const cbor = @import("cbor");
const EditSet = @import("EditSet");
const log = @import("log");
const tracy = @import("tracy");
const file_watcher = @import("file_watcher");
const FileStore = @import("FileStore");
const EditorConfig = @import("EditorConfig");
const file_type_config = @import("file_type_config");
const lsp_config = @import("lsp_config");
const root = @import("soft_root").root;
const config = @import("config");
const Buffer = @import("Buffer");
const file_link = @import("file_link");
const builtin = @import("builtin");

const Project = @import("Project.zig");
const Repo = @import("Repo.zig");
const LSPClient = @import("LSPClient.zig");
const git = @import("git");
pub const SourceLocation = Project.SourceLocation;

pid: tp.pid_ref,

const Self = @This();
const module_name = @typeName(Self);
const request_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

pub const FilePos = Project.FilePos;

pub const Error = ProjectError || ProjectManagerError;

pub const ProjectError = error{NoProject};
pub const RepoError = error{NoRepo};
pub const LspStatus = Project.LspStatus;
pub const ApplyEditResult = Project.ApplyEditResult;
pub const CodeActionTrigger = Project.CodeActionTrigger;
pub const CodeActionPreference = @import("LSPClient.zig").CodeActionPreference;
pub const FileOperation = @import("LSPClient.zig").FileOperation;
pub const FileConflict = @import("LSPClient.zig").FileConflict;
pub const FileScope = @import("LSPClient.zig").FileScope;
pub const write_code_fence = @import("LSPClient.zig").write_code_fence;

pub const test_internal = struct {
    pub const write_workspace_edit = @import("LSPClient.zig").write_workspace_edit;
    pub const make_URI = @import("LSPClient.zig").make_URI;
    pub const file_uri_to_path = @import("LSPClient.zig").file_uri_to_path;
    pub const write_diagnostics_in_range = @import("LSPClient.zig").write_diagnostics_in_range;
    pub const ServerCapabilities = @import("LSPClient.zig").ServerCapabilities;
    pub const write_code_actions = @import("LSPClient.zig").write_code_actions;
    pub const write_configuration = @import("LSPClient.zig").write_configuration;
    pub const DocumentHashes = @import("LSPClient.zig").DocumentHashes;
    pub const write_did_change = @import("LSPClient.zig").write_did_change;
    pub const write_code_fence = @import("LSPClient.zig").write_code_fence;
};

const SpawnError = (OutOfMemoryError || error{ThespianSpawnFailed});
const OutOfMemoryError = error{OutOfMemory};
const FileSystemError = error{FileSystem};
const SetCwdError = error{ OperationUnsupported, UnrecognizedVolume };
const CallError = tp.CallError;
const ProjectManagerError = (SpawnError || error{ ProjectManagerFailed, InvalidProjectDirectory });

pub fn get() SpawnError!Self {
    const pid = tp.env.get().proc(module_name);
    return if (pid.expired()) create() else .{ .pid = pid };
}

fn send(message: anytype) ProjectManagerError!void {
    return (try get()).pid.send(message) catch error.ProjectManagerFailed;
}

fn send_if_running(message: anytype) ProjectManagerError!void {
    const pid = tp.env.get().proc(module_name);
    if (pid.expired()) return;
    return pid.send(message) catch error.ProjectManagerFailed;
}

fn create() SpawnError!Self {
    const pid = try Process.create();
    defer pid.deinit();
    tp.env.get().proc_set(module_name, pid.ref());
    return .{ .pid = tp.env.get().proc(module_name) };
}

pub fn start() SpawnError!void {
    _ = try get();
}

pub fn subscribe_lsp_status() ProjectManagerError!void {
    return send(.{"subscribe_lsp_status"});
}

pub fn unsubscribe_lsp_status() ProjectManagerError!void {
    return send_if_running(.{"unsubscribe_lsp_status"});
}

pub fn shutdown() void {
    const pid = tp.env.get().proc(module_name);
    if (pid.expired()) {
        tp.self_pid().send(.{ "project_manager", "shutdown" }) catch {};
        return;
    }
    pid.send(.{"shutdown"}) catch {};
}

pub fn shutdown_restarted(shut_down: tp.pid_ref) void {
    const pid = tp.env.get().proc(module_name);
    if (pid.expired() or pid.instance_id() == shut_down.instance_id()) return;
    pid.send(.{"shutdown"}) catch {};
}

pub fn request_file_store() ProjectManagerError!void {
    return send(.{"request_file_store"});
}

pub fn open(rel_project_directory: []const u8) (ProjectManagerError || FileSystemError || std.Io.File.OpenError || SetCwdError)!?[]const u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const io = root.get_io();
    const len = std.Io.Dir.cwd().realPathFile(io, rel_project_directory, &path_buf) catch {
        return null;
    };
    const project_directory = path_buf[0..len];
    const current_project = tp.env.get().str("project");
    if (std.mem.eql(u8, current_project, project_directory)) return current_project;
    if (!root.is_directory(project_directory)) return error.InvalidProjectDirectory;
    var dir = try std.Io.Dir.openDirAbsolute(io, project_directory, .{});
    try std.process.setCurrentDir(io, dir);
    dir.close(io);
    tp.env.get().str_set("project", project_directory);
    try send(.{ "open", project_directory });
    return tp.env.get().str("project");
}

pub fn close(project_directory: []const u8) (ProjectManagerError || error{CloseCurrentProject})!void {
    const current_project = tp.env.get().str("project");
    if (std.mem.eql(u8, current_project, project_directory)) return error.CloseCurrentProject;
    return send(.{ "close", project_directory });
}

pub fn request_n_most_recent_file(allocator: std.mem.Allocator, n: usize) (CallError || ProjectError || cbor.Error)!?[]const u8 {
    const io = root.get_io();
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    const rsp = try (try get()).pid.call(io, allocator, request_timeout, .{ "request_n_most_recent_file", project, n });
    defer allocator.free(rsp.buf);
    var file_path: []const u8 = undefined;
    return if (try cbor.match(rsp.buf, .{tp.extract(&file_path)})) try allocator.dupe(u8, file_path) else null;
}

pub fn request_most_recent_file(allocator: std.mem.Allocator) (CallError || ProjectError || cbor.Error)!?[]const u8 {
    return request_n_most_recent_file(allocator, 0);
}

pub fn request_recent_files(max: usize) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_recent_files", project, max });
}

/// replies {"PRJ", "vcs_repo", path, root}, with a null root outside a repository
/// path is absolute, relative to the project, or empty for the project itself
/// refresh runs the discovery again, for a directory that may have become a repository
pub fn request_vcs_repo(path: []const u8, refresh: bool) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_vcs_repo", project, path, refresh });
}

pub fn file_open(abs_path: []const u8) ProjectManagerError!void {
    return send(.{ "file_open", abs_path });
}

pub fn file_close(abs_path: []const u8) ProjectManagerError!void {
    return send(.{ "file_close", abs_path });
}

pub const EditorConfigClientOp = enum { add, remove };

pub fn editorconfig_client(op: EditorConfigClientOp) ProjectManagerError!void {
    return send(.{ "editorconfig_client", op });
}

pub fn hold_vcs_repo(repo_root: []const u8) ProjectManagerError!void {
    return send(.{ "hold_vcs_repo", repo_root });
}

pub fn release_vcs_repo(repo_root: []const u8) ProjectManagerError!void {
    return send(.{ "release_vcs_repo", repo_root });
}

pub fn request_vcs_status_files(repo_root: []const u8) ProjectManagerError!void {
    return send(.{ "request_vcs_status_files", repo_root });
}

pub fn request_sync_with_vcs() (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "sync_with_vcs", project });
}

pub fn request_recent_projects() (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    return send(.{ "request_recent_projects", project });
}

pub fn query_recent_files(max: usize, query: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "query_recent_files", project, max, query });
}

pub fn request_path_files(max: usize, path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_path_files", project, max, path });
}

pub fn request_open_projects(allocator: std.mem.Allocator) (ProjectManagerError || CallError)!tp.message {
    return (try get()).pid.call(root.get_io(), allocator, request_timeout, .{"request_open_projects"});
}

pub fn request_language_servers(allocator: std.mem.Allocator) (ProjectManagerError || CallError)!tp.message {
    return (try get()).pid.call(root.get_io(), allocator, request_timeout, .{"request_language_servers"});
}

pub fn request_repositories(allocator: std.mem.Allocator) (ProjectManagerError || CallError)!tp.message {
    return (try get()).pid.call(root.get_io(), allocator, request_timeout, .{"request_repositories"});
}

pub fn request_tasks(allocator: std.mem.Allocator) (ProjectError || CallError)!tp.message {
    const io = root.get_io();
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return (try get()).pid.call(io, allocator, request_timeout, .{ "request_tasks", project });
}

pub fn request_vcs_status(repo_root: []const u8) ProjectManagerError!void {
    return send(.{ "request_vcs_status", repo_root });
}

pub fn request_vcs_id(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_vcs_id", project, file_path });
}

pub fn request_vcs_first_change(repo_root: []const u8, file_path: []const u8, staged: bool) ProjectManagerError!void {
    return send(.{ "request_vcs_first_change", repo_root, file_path, staged });
}

pub const VcsDiffMode = Project.VcsDiffMode;

pub fn request_vcs_diff(repo_root: []const u8, file_path: []const u8, orig_path: []const u8, mode: VcsDiffMode, context_lines: usize) ProjectManagerError!void {
    return send(.{ "request_vcs_diff", repo_root, file_path, orig_path, mode, context_lines });
}

pub fn request_vcs_hunk_headers(repo_root: []const u8, file_path: []const u8, mode: VcsDiffMode) ProjectManagerError!void {
    return send(.{ "request_vcs_hunk_headers", repo_root, file_path, mode });
}

pub const VcsIndexUpdate = Project.VcsIndexUpdate;

pub fn request_vcs_update_index(repo_root: []const u8, update: VcsIndexUpdate, file_paths: []const []const u8) ProjectManagerError!void {
    return send(.{ "request_vcs_update_index", repo_root, update, file_paths });
}

pub fn request_vcs_apply_patch(repo_root: []const u8, update: VcsIndexUpdate, patch: []const u8) ProjectManagerError!void {
    return send(.{ "request_vcs_apply_patch", repo_root, update, patch });
}

pub const VcsFileState = Project.VcsFileState;
pub const VcsFileKind = Repo.FileKind;

pub fn request_vcs_file_state(id: usize, file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_vcs_file_state", project, id, file_path });
}

pub fn request_vcs_content(file_path: []const u8, vcs_id: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_vcs_content", project, file_path, vcs_id });
}

pub fn request_vcs_blame(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "request_vcs_blame", project, file_path });
}

pub fn restart_language_server(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "restart_language_server", project, file_path });
}

pub const SendSettings = Project.SendSettings;

pub fn lsp_settings_changed(lsp_name: []const u8, mode: SendSettings) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    const settings = lsp_config.get_settings(project, lsp_name) orelse &.{};
    defer lsp_config.allocator.free(settings);
    return send(.{ "lsp_settings_changed", project, lsp_name, settings, mode });
}

pub fn add_task(task: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "add_task", project, task });
}

pub fn delete_task(task: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "delete_task", project, task });
}

pub fn did_open(file_path: []const u8, file_type: file_type_config, version: usize, hash: EditSet.Hash, text: []const u8, ephemeral: bool) (ProjectManagerError || ProjectError)!void {
    if (ephemeral) return;
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    const language_server = file_type.language_server orelse return;
    const language_server_protocol = file_type.protocol;
    const language_server_options = if (file_type.language_server) |lsp| lsp_config.get(project, lsp[0]) orelse &.{} else &.{};
    defer lsp_config.allocator.free(language_server_options);
    const settings_file = if (file_type.language_server) |lsp| lsp_config.get_settings(project, lsp[0]) else null;
    defer if (settings_file) |settings| lsp_config.allocator.free(settings);
    const language_server_settings = settings_file orelse file_type.language_server_settings orelse &.{};
    const language_id = file_type.language_id orelse file_type.name;
    return send(.{ "did_open", project, file_path, language_id, language_server, language_server_options, language_server_settings, language_server_protocol, version, hash, text });
}

pub fn did_change(file_path: []const u8, version: usize, hash: EditSet.Hash, edit_set: cbor.Raw) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "did_change", project, file_path, version, hash, edit_set });
}

pub fn did_change_full(file_path: []const u8, version: usize, hash: EditSet.Hash, text: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "did_change_full", project, file_path, version, hash, text });
}

pub fn did_save(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "did_save", project, file_path });
}

pub fn file_deleted(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "file_deleted", project, file_path });
}

pub fn did_close(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "did_close", project, file_path });
}

pub fn goto_definition(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "goto_definition", project, source_location });
}

pub fn goto_declaration(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "goto_declaration", project, source_location });
}

pub fn goto_implementation(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "goto_implementation", project, source_location });
}

pub fn goto_type_definition(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "goto_type_definition", project, source_location });
}

pub fn references(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "references", project, source_location });
}

pub fn highlight_references(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "highlight_references", project, source_location });
}

pub fn completion(source_location: SourceLocation, token: u32) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "completion", project, source_location, token });
}

pub fn completion_resolve(file_path: []const u8, token: u32, item: cbor.Raw) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "completion_resolve", project, file_path, token, item });
}

pub fn code_actions(file_path: []const u8, range: [4]usize, only: []const u8, trigger: CodeActionTrigger, token: u32) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "code_actions", project, file_path, range, only, trigger, token });
}

pub fn workspace_edit_done(reply: cbor.Raw, result: ApplyEditResult, reason: []const u8) (ProjectManagerError || ProjectError)!void {
    return send(.{ "workspace_edit_done", reply, result, reason });
}

pub fn apply_code_action(file_path: []const u8, action: cbor.Raw) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "apply_code_action", project, file_path, action });
}

pub fn resend_diagnostics(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "resend_diagnostics", project, file_path });
}

pub fn symbols(file_path: []const u8) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "symbols", project, file_path });
}

pub fn rename_symbol(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "rename_symbol", project, source_location });
}

pub fn hover(source_location: SourceLocation) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "hover", project, source_location });
}

pub fn update_mru(source_location: SourceLocation, ephemeral: bool) (ProjectManagerError || ProjectError)!void {
    if (ephemeral) return;
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;
    return send(.{ "update_mru", project, source_location });
}

pub fn get_mru_position(allocator: std.mem.Allocator, file_path: []const u8, ctx: anytype) (ProjectManagerError || ProjectError)!void {
    const project = tp.env.get().str("project");
    if (project.len == 0)
        return error.NoProject;

    const cp = @import("completion.zig");
    return cp.send(allocator, (try get()).pid, .{ "get_mru_position", project, file_path }, ctx);
}

fn expand_env(allocator: std.mem.Allocator, template: []const u8) error{OutOfMemory}!?[]const u8 {
    const open_tag = "{{env:";
    const close_tag = "}}";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var rest = template;
    while (std.mem.indexOf(u8, rest, open_tag)) |tag_start| {
        const after = rest[tag_start + open_tag.len ..];
        const tag_end = std.mem.indexOf(u8, after, close_tag) orelse break;
        const value = root.get_init().environ_map.get(after[0..tag_end]) orelse return null;
        try out.appendSlice(allocator, rest[0..tag_start]);
        try out.appendSlice(allocator, value);
        rest = after[tag_end + close_tag.len ..];
    }
    try out.appendSlice(allocator, rest);
    return try out.toOwnedSlice(allocator);
}

pub fn same_directory(path: []const u8, dir: []const u8) bool {
    const a = strip_trailing_separators(path);
    const b = strip_trailing_separators(dir);
    if (a.len != b.len) return false;
    if (builtin.os.tag != .windows) return std.mem.eql(u8, a, b);
    return eql_path_windows(a, b);
}

fn eql_path_windows(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const la = if (ca == '\\') '/' else std.ascii.toLower(ca);
        const lb = if (cb == '\\') '/' else std.ascii.toLower(cb);
        if (la != lb) return false;
    }
    return true;
}

pub fn strip_trailing_separators(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and std.fs.path.isSep(path[end - 1])) : (end -= 1) {}
    return path[0..end];
}

const Process = struct {
    allocator: std.mem.Allocator,
    parent: tp.pid,
    logger: log.Logger,
    receiver: Receiver,
    projects: ProjectsMap,
    repos: std.StringHashMapUnmanaged(*Repo) = .empty,
    repo_dirs: std.StringHashMapUnmanaged(?*Repo) = .empty,
    repo_discoveries: std.ArrayList(*RepoDiscovery) = .empty,
    /// open files by absolute path, and the repository they hold once discovered
    open_files: std.StringHashMapUnmanaged(?*Repo) = .empty,
    non_indexed: []const []const u8,
    watch_non_indexed: bool,
    file_store: ?tp.pid = null,
    editorconfig: ?tp.pid = null,

    const InvalidArgumentError = error{InvalidArgument};
    const UnsupportedError = error{Unsupported};

    const Receiver = tp.Receiver(*Process);
    const ProjectsMap = std.StringHashMapUnmanaged(*Project);

    const RepoDiscovery = struct {
        dir: []const u8,
        lines: std.ArrayList([]const u8) = .empty,
        waiters: std.ArrayList(RepoWaiter) = .empty,

        fn deinit(self: *RepoDiscovery, allocator: std.mem.Allocator) void {
            for (self.lines.items) |line| allocator.free(line);
            self.lines.deinit(allocator);
            for (self.waiters.items) |*waiter| waiter.deinit(allocator);
            self.waiters.deinit(allocator);
            allocator.free(self.dir);
            allocator.destroy(self);
        }
    };

    const FileRequest = struct {
        args: Args,
        to: tp.pid,
        abs_path: []const u8,

        const Args = struct {
            kind: enum { vcs_id, vcs_content, vcs_file_state },
            /// the path as the editor sent it, for the reply
            path: []const u8,
            vcs_id: []const u8 = "",
            id: usize = 0,
        };

        fn init(allocator: std.mem.Allocator, from: tp.pid_ref, project_directory: []const u8, args: Args) error{OutOfMemory}!FileRequest {
            const abs_path = try resolve_file_path(allocator, project_directory, args.path);
            errdefer allocator.free(abs_path);
            const path = try allocator.dupe(u8, args.path);
            errdefer allocator.free(path);
            const vcs_id = try allocator.dupe(u8, args.vcs_id);
            return .{
                .args = .{ .kind = args.kind, .path = path, .vcs_id = vcs_id, .id = args.id },
                .to = from.clone(),
                .abs_path = abs_path,
            };
        }

        fn deinit(self: *FileRequest, allocator: std.mem.Allocator) void {
            self.to.deinit();
            allocator.free(self.abs_path);
            allocator.free(self.args.path);
            allocator.free(self.args.vcs_id);
        }
    };

    const RepoWaiter = union(enum) {
        project: usize,
        file: FileRequest,
        /// the absolute path of an open file
        hold: []const u8,
        reply: struct { to: tp.pid, path: []const u8 },

        fn deinit(self: *RepoWaiter, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .project => {},
                .file => |*request| request.deinit(allocator),
                .hold => |path| allocator.free(path),
                .reply => |*reply| {
                    reply.to.deinit();
                    allocator.free(reply.path);
                },
            }
        }
    };
    const RecentProject = struct {
        name: []const u8,
        last_used: i128,
    };

    fn create() SpawnError!tp.pid {
        const allocator = std.heap.c_allocator;
        const self = try allocator.create(Process);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .parent = tp.self_pid().clone(),
            .logger = log.logger(module_name),
            .receiver = .init(receive, dtor, self),
            .projects = .empty,
            .non_indexed = &.{},
            .watch_non_indexed = false,
        };
        self.load_settings();
        return tp.spawn_link(self.allocator, self, Process.start, module_name);
    }

    fn dtor(self: *Process) void {
        self.shutdown_editorconfig();
        self.shutdown_file_store();
        var i = self.projects.iterator();
        while (i.next()) |p| {
            self.allocator.free(p.key_ptr.*);
            p.value_ptr.*.deinit();
            self.allocator.destroy(p.value_ptr.*);
        }
        self.projects.deinit(self.allocator);
        for (self.repo_discoveries.items) |discovery| discovery.deinit(self.allocator);
        self.repo_discoveries.deinit(self.allocator);
        var i_files = self.open_files.keyIterator();
        while (i_files.next()) |path| self.allocator.free(path.*);
        self.open_files.deinit(self.allocator);
        var i_dirs = self.repo_dirs.keyIterator();
        while (i_dirs.next()) |dir| self.allocator.free(dir.*);
        self.repo_dirs.deinit(self.allocator);
        var i_repos = self.repos.valueIterator();
        while (i_repos.next()) |repo| {
            repo.*.deinit();
            self.allocator.destroy(repo.*);
        }
        self.repos.deinit(self.allocator);
        for (self.non_indexed) |dir| self.allocator.free(dir);
        self.allocator.free(self.non_indexed);
        self.parent.deinit();
        self.logger.deinit();
        self.allocator.destroy(self);
    }

    fn start(self: *Process) tp.result {
        _ = tp.set_trap(true);
        tp.receive(&self.receiver);
    }

    fn receive(self: *Process, from: tp.pid_ref, m: tp.message) tp.result {
        return self.receive_safe(from, m) catch |e| switch (e) {
            error.ExitNormal => tp.exit_normal(),
            error.ClientFailed => {
                const err = tp.exit_error(e, @errorReturnTrace());
                self.logger.err("receive", err);
                return err;
            },
            else => {
                const err = tp.exit_error(e, @errorReturnTrace());
                self.logger.err("receive", err);
            },
        };
    }

    fn receive_safe(self: *Process, from: tp.pid_ref, m: tp.message) (error{ ExitNormal, ClientFailed } || cbor.Error)!void {
        var project_directory: []const u8 = undefined;
        var path: []const u8 = undefined;
        var staged: bool = undefined;
        var index_update: VcsIndexUpdate = undefined;
        var diff_mode: VcsDiffMode = undefined;
        var context_lines: usize = undefined;
        var paths_cbor: []const u8 = undefined;
        var repo_root: []const u8 = undefined;
        var refresh: bool = undefined;
        var patch: []const u8 = undefined;
        var orig_path: []const u8 = undefined;
        var query: []const u8 = undefined;
        var file_type: []const u8 = undefined;
        var language_server: []const u8 = undefined;
        var language_server_options: []const u8 = undefined;
        var language_server_settings: []const u8 = undefined;
        var send_settings: SendSettings = undefined;
        var language_server_protocol: file_type_config.ProtocolLevel = undefined;
        var method: []const u8 = undefined;
        var cbor_id: []const u8 = undefined;
        var params_cb: []const u8 = undefined;
        var max: usize = 0;
        var version: usize = 0;
        var hash: EditSet.Hash = 0;
        var text: []const u8 = undefined;
        var n: usize = 0;
        var task: []const u8 = undefined;
        var context: usize = undefined;
        var tag: []const u8 = undefined;
        var message: []const u8 = undefined;
        var vcs_id: []const u8 = undefined;
        var source_location: SourceLocation = undefined;
        var token: u32 = 0;
        var item: []const u8 = undefined;
        var apply_edit_result: ApplyEditResult = undefined;
        var code_action_trigger: CodeActionTrigger = undefined;
        var range: Project.Range = undefined;

        var event_type: file_watcher.EventType = undefined;
        var object_type: file_watcher.ObjectType = undefined;
        var from_path: []const u8 = undefined;
        var mtime_high: i64 = 0;
        var exit_code: i64 = 0;
        var mtime_low: i64 = 0;

        if (try cbor.match(m.buf, .{ "FW", "rename", tp.extract(&from_path), tp.extract(&path), tp.extract(&object_type) })) {
            self.handle_file_watch_rename(from_path, path, object_type);
        } else if (try cbor.match(m.buf, .{ "FW", "change", tp.extract(&path), tp.extract(&event_type), tp.extract(&object_type) })) {
            self.handle_file_watch_event(path, event_type, object_type);
        } else if (try cbor.match(m.buf, .{ "VW", "rename", tp.extract(&from_path), tp.extract(&path), tp.any })) {
            self.handle_vcs_watch_event(from_path);
            self.handle_vcs_watch_event(path);
        } else if (try cbor.match(m.buf, .{ "VW", "change", tp.extract(&path), tp.any, tp.any })) {
            self.handle_vcs_watch_event(path);
        } else if (try cbor.match(m.buf, .{ "RW", "rename", tp.extract(&from_path), tp.extract(&path), tp.any })) {
            self.repo_path_changed(from_path);
            self.repo_path_changed(path);
        } else if (try cbor.match(m.buf, .{ "RW", "change", tp.extract(&path), tp.any, tp.any })) {
            self.repo_path_changed(path);
        } else if (try cbor.match(m.buf, .{ "vcs_repo_idle", tp.extract(&path) })) {
            if (self.repos.get(path)) |repo| repo.idle_timeout();
        } else if (try cbor.match(m.buf, .{ "vcs_changed_timeout", tp.extract(&path) })) {
            if (self.repos.get(path)) |repo| repo.vcs_changed_timeout();
        } else if (try cbor.match(m.buf, .{ "FS", "stat", tp.any, tp.extract(&path), tp.extract(&mtime_high), tp.extract(&mtime_low) })) {
            self.handle_file_store_mtime(path, mtime_high, mtime_low);
        } else if (try cbor.match(m.buf, .{ "walk_tree_entry", tp.extract(&project_directory), tp.more })) {
            if (self.projects.get(project_directory)) |project|
                project.walk_tree_entry(m) catch |e| self.logger.err("walk_tree_entry", e);
        } else if (try cbor.match(m.buf, .{ "walk_tree_done", tp.extract(&project_directory) })) {
            if (self.projects.get(project_directory)) |project|
                project.walk_tree_done(self.parent.ref()) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "rev_parse", tp.more })) {
            const request: *Repo.VcsIdRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "cat_file", tp.more })) {
            const request: *Repo.VcsContentRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "ls_tree", tp.more }) or
            try cbor.match(m.buf, .{ "git", tp.extract(&context), "file_status", tp.more }))
        {
            const request: *Repo.VcsFileStateRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "update_index", tp.more }) or
            try cbor.match(m.buf, .{ "git", tp.extract(&context), "apply_patch", tp.more }))
        {
            const request: *Repo.VcsIndexUpdateRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "diff", tp.more })) {
            const request: *Repo.VcsDiffRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "first_change", tp.more })) {
            const request: *Repo.VcsFirstChangeRequest = @ptrFromInt(context);
            self.process_repo_response(request.repo, m);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "blame", tp.more })) {
            const request: *Project.GitBlameRequest = @ptrFromInt(context);
            if (self.project_from_ref(request.project)) |project|
                project.process_git_response(self.parent.ref(), m) catch |e| self.logger.err("git-blame", e);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "status", tp.more })) {
            const repo: *Repo = @ptrFromInt(context);
            repo.process_status(self.parent.ref(), m) catch |e| self.logger.err("git-status", e);
            if (try cbor.match(m.buf, .{ "git", tp.any, "status", tp.null_ })) self.repo_status_done(repo);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "discover", tp.extract(&path) })) {
            const discovery: *RepoDiscovery = @ptrFromInt(context);
            const line = LSPClient.convert_path(self.allocator.dupe(u8, path) catch |e| return self.logger.err("git-discover", e));
            discovery.lines.append(self.allocator, line) catch |e| {
                self.allocator.free(line);
                self.logger.err("git-discover", e);
            };
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), "discover", tp.extract(&exit_code) })) {
            self.repo_discovery_done(@ptrFromInt(context), exit_code);
        } else if (try cbor.match(m.buf, .{ "git", tp.extract(&context), tp.more })) {
            const project: *Project = @ptrFromInt(context);
            project.process_git(self.parent.ref(), m) catch {};
            if (try cbor.match(m.buf, .{ "git", tp.any, "workspace_path", tp.string }))
                self.discover_project_repo(project)
            else if (try cbor.match(m.buf, .{ "git", tp.any, "workspace_path", tp.null_ }))
                self.link_repo(context, null);
        } else if (try cbor.match(m.buf, .{ "update_mru", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.update_mru(project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "child", tp.extract(&project_directory), tp.extract(&language_server), "notify", tp.extract(&method), tp.extract_cbor(&params_cb) })) {
            self.dispatch_notify(project_directory, language_server, method, params_cb) catch |e| return self.logger.err("lsp-handling", e);
        } else if (try cbor.match(m.buf, .{ "child", tp.extract(&project_directory), tp.extract(&language_server), "request", tp.extract(&method), tp.extract_cbor(&cbor_id), tp.extract_cbor(&params_cb) })) {
            self.dispatch_request(from, project_directory, language_server, method, cbor_id, params_cb) catch |e| return self.logger.err("lsp-handling", e);
        } else if (try cbor.match(m.buf, .{ "child", tp.extract(&project_directory), tp.extract(&language_server), "not found" })) {
            self.handle_lsp_not_found(project_directory, language_server);
        } else if (try cbor.match(m.buf, .{ "child", tp.extract(&project_directory), tp.extract(&language_server), "done" })) {
            self.handle_lsp_terminated(from, project_directory, language_server) catch |e|
                self.logger.err("lsp-restart", e);
        } else if (try cbor.match(m.buf, .{ "open", tp.extract(&project_directory) })) {
            self.open(project_directory) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "close", tp.extract(&project_directory) })) {
            self.close(project_directory) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_n_most_recent_file", tp.extract(&project_directory), tp.extract(&n) })) {
            self.request_n_most_recent_file(from, project_directory, n) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_recent_files", tp.extract(&project_directory), tp.extract(&max) })) {
            self.request_recent_files(from, project_directory, max) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "file_open", tp.extract(&path) })) {
            self.forward_file_open_to_editorconfig(from, m, path);
            self.vcs_file_open(path) catch |e| self.logger.err("vcs_file_open", e);
        } else if (try cbor.match(m.buf, .{ "file_close", tp.extract(&path) })) {
            self.forward_to_editorconfig(from, m);
            self.vcs_file_close(path) catch |e| self.logger.err("vcs_file_close", e);
        } else if (try cbor.match(m.buf, .{ "editorconfig_client", tp.more })) {
            self.forward_to_editorconfig(from, m);
        } else if (try cbor.match(m.buf, .{ "hold_vcs_repo", tp.extract(&repo_root) })) {
            if (self.repos.get(repo_root)) |repo| repo.hold(self.should_watch_worktree(repo.root));
        } else if (try cbor.match(m.buf, .{ "release_vcs_repo", tp.extract(&repo_root) })) {
            if (self.repos.get(repo_root)) |repo| repo.release();
        } else if (try cbor.match(m.buf, .{ "request_vcs_repo", tp.extract(&project_directory), tp.extract(&path), tp.extract(&refresh) })) {
            self.request_vcs_repo(from, project_directory, path, refresh) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_status_files", tp.extract(&repo_root) })) {
            self.request_vcs_status_files(from, repo_root) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "sync_with_vcs", tp.extract(&project_directory) })) {
            self.request_sync_with_vcs(from, project_directory) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_recent_projects", tp.extract(&project_directory) })) {
            self.request_recent_projects(from, project_directory) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "query_recent_files", tp.extract(&project_directory), tp.extract(&max), tp.extract(&query) })) {
            self.query_recent_files(from, project_directory, max, query) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_path_files", tp.extract(&project_directory), tp.extract(&max), tp.extract(&path) })) {
            self.request_path_files(from, project_directory, max, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{"request_repositories"})) {
            self.request_repositories(from) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{"request_open_projects"})) {
            self.request_open_projects(from) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{"request_language_servers"})) {
            self.request_language_servers(from) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_tasks", tp.extract(&project_directory) })) {
            self.request_tasks(from, project_directory) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_status", tp.extract(&repo_root) })) {
            self.request_vcs_status(from, repo_root) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_update_index", tp.extract(&repo_root), tp.extract(&index_update), tp.extract_cbor(&paths_cbor) })) {
            self.request_vcs_update_index(from, repo_root, index_update, paths_cbor) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_apply_patch", tp.extract(&repo_root), tp.extract(&index_update), tp.extract(&patch) })) {
            self.request_vcs_apply_patch(from, repo_root, index_update, patch) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_diff", tp.extract(&repo_root), tp.extract(&path), tp.extract(&orig_path), tp.extract(&diff_mode), tp.extract(&context_lines) })) {
            self.request_vcs_diff(from, repo_root, path, orig_path, diff_mode, context_lines) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_hunk_headers", tp.extract(&repo_root), tp.extract(&path), tp.extract(&diff_mode) })) {
            self.request_vcs_hunk_headers(from, repo_root, path, diff_mode) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_first_change", tp.extract(&repo_root), tp.extract(&path), tp.extract(&staged) })) {
            self.request_vcs_first_change(from, repo_root, path, staged) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "request_vcs_id", tp.extract(&project_directory), tp.extract(&path) })) {
            self.request_file(from, project_directory, .{ .kind = .vcs_id, .path = path });
        } else if (try cbor.match(m.buf, .{ "request_vcs_file_state", tp.extract(&project_directory), tp.extract(&n), tp.extract(&path) })) {
            self.request_file(from, project_directory, .{ .kind = .vcs_file_state, .path = path, .id = n });
        } else if (try cbor.match(m.buf, .{ "request_vcs_content", tp.extract(&project_directory), tp.extract(&path), tp.extract(&vcs_id) })) {
            self.request_file(from, project_directory, .{ .kind = .vcs_content, .path = path, .vcs_id = vcs_id });
        } else if (try cbor.match(m.buf, .{ "add_task", tp.extract(&project_directory), tp.extract(&task) })) {
            self.add_task(project_directory, task) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "delete_task", tp.extract(&project_directory), tp.extract(&task) })) {
            self.delete_task(project_directory, task) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "did_open", tp.extract(&project_directory), tp.extract(&path), tp.extract(&file_type), tp.extract_cbor(&language_server), tp.extract(&language_server_options), tp.extract(&language_server_settings), tp.extract(&language_server_protocol), tp.extract(&version), tp.extract(&hash), tp.extract(&text) })) {
            self.did_open(project_directory, path, file_type, language_server, language_server_options, language_server_settings, language_server_protocol, version, hash, text) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "did_change", tp.extract(&project_directory), tp.extract(&path), tp.extract(&version), tp.extract(&hash), tp.extract_cbor(&params_cb) })) {
            self.did_change(project_directory, path, version, hash, .{ .bytes = params_cb }) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "did_change_full", tp.extract(&project_directory), tp.extract(&path), tp.extract(&version), tp.extract(&hash), tp.extract(&text) })) {
            self.did_change_full(project_directory, path, version, hash, text) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "did_save", tp.extract(&project_directory), tp.extract(&path) })) {
            self.did_save(project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "file_deleted", tp.extract(&project_directory), tp.extract(&path) })) {
            self.file_deleted(project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "did_close", tp.extract(&project_directory), tp.extract(&path) })) {
            self.did_close(project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "goto_definition", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.goto_definition(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "goto_declaration", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.goto_declaration(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "goto_implementation", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.goto_implementation(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "goto_type_definition", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.goto_type_definition(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "references", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.references(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "highlight_references", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.highlight_references(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "symbols", tp.extract(&project_directory), tp.extract(&path) })) {
            self.symbols(from, project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "completion", tp.extract(&project_directory), tp.extract(&source_location), tp.extract(&token) })) {
            self.completion(from, project_directory, &source_location, token) catch |e| {
                LSPClient.send_completion_done(from, token, source_location.src.path, source_location.src.line, source_location.src.column);
                return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
            };
        } else if (try cbor.match(m.buf, .{ "completion_resolve", tp.extract(&project_directory), tp.extract(&path), tp.extract(&token), tp.extract_cbor(&item) })) {
            self.completion_resolve(from, project_directory, path, token, item) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "code_actions", tp.extract(&project_directory), tp.extract(&path), .{ tp.extract(&range.start.line), tp.extract(&range.start.character), tp.extract(&range.end.line), tp.extract(&range.end.character) }, tp.extract(&text), tp.extract(&code_action_trigger), tp.extract(&token) })) {
            self.code_actions(from, project_directory, path, range, text, code_action_trigger, token) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "resend_diagnostics", tp.extract(&project_directory), tp.extract(&path) })) {
            if (self.projects.get(project_directory)) |project|
                project.resend_diagnostics(from, path) catch |e| self.logger.err("resend-diagnostics", e);
        } else if (try cbor.match(m.buf, .{ "execute_code_action", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&params_cb) })) {
            if (self.projects.get(project_directory)) |project|
                project.execute_code_action(self.parent.ref(), language_server, params_cb) catch |e| self.logger.err("lsp-code-action", e);
        } else if (try cbor.match(m.buf, .{ "lsp_initialized", tp.extract(&project_directory), tp.extract(&language_server) })) {
            if (self.projects.get(project_directory)) |project|
                project.lsp_initialized(language_server) catch |e| self.logger.err("lsp-initialized", e);
        } else if (try cbor.match(m.buf, .{ "lsp_capabilities", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&params_cb) })) {
            if (self.projects.get(project_directory)) |project|
                project.set_lsp_capabilities(language_server, params_cb) catch |e| self.logger.err("lsp-capabilities", e);
        } else if (try cbor.match(m.buf, .{ "lsp_server_info", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&params_cb) })) {
            if (self.projects.get(project_directory)) |project|
                project.set_lsp_server_info(language_server, params_cb) catch |e| self.logger.err("lsp-server-info", e);
        } else if (try cbor.match(m.buf, .{ "workspace_edit_done", .{ "apply_edit_response", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&cbor_id) }, tp.extract(&apply_edit_result), tp.extract(&text) })) {
            self.apply_edit_response(project_directory, language_server, cbor_id, apply_edit_result, text) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "workspace_edit_done", .{ "execute_command", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&params_cb) }, tp.extract(&apply_edit_result), tp.string })) {
            if (apply_edit_result == .applied)
                self.execute_command(project_directory, language_server, params_cb) catch |e| return self.logger.err("execute-command", e);
        } else if (try cbor.match(m.buf, .{ "execute_command", tp.extract(&project_directory), tp.extract(&language_server), tp.extract_cbor(&params_cb) })) {
            self.execute_command(project_directory, language_server, params_cb) catch |e| return self.logger.err("execute-command", e);
        } else if (try cbor.match(m.buf, .{ "apply_code_action", tp.extract(&project_directory), tp.extract(&path), tp.extract_cbor(&item) })) {
            self.apply_code_action(from, project_directory, path, item) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "rename_symbol", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.rename_symbol(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "hover", tp.extract(&project_directory), tp.extract(&source_location) })) {
            self.hover(from, project_directory, &source_location) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "get_mru_position", tp.extract(&project_directory), tp.extract(&path) })) {
            self.get_mru_position(from, project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "lsp", "msg", tp.extract(&tag), tp.extract(&message) })) {
            if (tp.env.get().is("lsp_verbose"))
                self.logger.print("{s}: {s}", .{ tag, message });
        } else if (try cbor.match(m.buf, .{ "lsp", "err", tp.extract(&tag), tp.extract(&message) })) {
            self.logger.print("{s} error: {s}", .{ tag, message });
        } else if (try cbor.match(m.buf, .{"request_file_store"})) {
            self.request_file_store(from) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{"shutdown"})) {
            self.shutdown_editorconfig();
            self.shutdown_file_store();
            self.persist_projects();
            from.send(.{ "project_manager", "shutdown" }) catch return error.ClientFailed;
            return error.ExitNormal;
        } else if (try cbor.match(m.buf, .{ "exit", "normal" })) {
            return;
        } else if (try cbor.match(m.buf, .{ "exit", "DEADSEND", tp.more })) {
            return;
        } else if (try cbor.match(m.buf, .{ "exit", "error.FileNotFound", tp.more })) {
            return;
        } else if (try cbor.match(m.buf, .{ "exit", "error.LspFailed", tp.more })) {
            return;
        } else if (try cbor.match(m.buf, .{ "exit", "error.SendFailed", tp.more })) {
            return;
        } else if (try cbor.match(m.buf, .{ "request_vcs_blame", tp.extract(&project_directory), tp.extract(&path) })) {
            self.request_vcs_blame(from, project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{ "lsp_settings_changed", tp.extract(&project_directory), tp.extract(&language_server), tp.extract(&language_server_settings), tp.extract(&send_settings) })) {
            if (self.projects.get(project_directory)) |project|
                project.lsp_settings_changed(language_server, language_server_settings, send_settings) catch |e| self.logger.err("lsp-settings", e);
        } else if (try cbor.match(m.buf, .{ "restart_language_server", tp.extract(&project_directory), tp.extract(&path) })) {
            self.restart_language_server(project_directory, path) catch |e| return from.forward_error(e, @errorReturnTrace()) catch error.ClientFailed;
        } else if (try cbor.match(m.buf, .{"subscribe_lsp_status"})) {
            self.subscribe_lsp_status(from);
        } else if (try cbor.match(m.buf, .{"unsubscribe_lsp_status"})) {
            self.unsubscribe_lsp_status(from);
        } else {
            self.logger.err("receive", tp.unexpected(m));
        }
    }

    fn subscribe_lsp_status(self: *Process, from: tp.pid_ref) void {
        var i = self.projects.valueIterator();
        while (i.next()) |project| project.*.add_lsp_status_subscriber(from);
    }

    fn unsubscribe_lsp_status(self: *Process, from: tp.pid_ref) void {
        var i = self.projects.valueIterator();
        while (i.next()) |project| project.*.remove_lsp_status_subscriber(from);
    }

    fn ensure_file_store(self: *Process) SpawnError!tp.pid_ref {
        if (self.file_store) |*pid| {
            if (pid.expired()) {
                pid.deinit();
                self.file_store = null;
            }
        }
        if (self.file_store == null)
            self.file_store = try FileStore.spawn();
        return self.file_store.?.ref();
    }

    fn request_file_store(self: *Process, from: tp.pid_ref) (SpawnError || error{FileStoreFailed})!void {
        const file_store = try self.ensure_file_store();
        file_store.send(.{ "client", from.instance_id() }) catch return error.FileStoreFailed;
    }

    fn ensure_editorconfig(self: *Process) SpawnError!tp.pid_ref {
        if (self.editorconfig) |*pid| {
            if (pid.expired()) {
                pid.deinit();
                self.editorconfig = null;
            }
        }
        if (self.editorconfig == null)
            self.editorconfig = try EditorConfig.spawn(try self.ensure_file_store());
        return self.editorconfig.?.ref();
    }

    fn forward_to_editorconfig(self: *Process, from: tp.pid_ref, m: tp.message) void {
        const editorconfig = self.ensure_editorconfig() catch |e| return self.logger.err("editorconfig", e);
        editorconfig.send(.{ from.instance_id(), cbor.Raw{ .bytes = m.buf } }) catch |e| self.logger.err("editorconfig", e);
    }

    fn forward_file_open_to_editorconfig(self: *Process, from: tp.pid_ref, m: tp.message, abs_path: []const u8) void {
        const editorconfig = self.ensure_editorconfig() catch |e| return self.logger.err("editorconfig", e);
        const project_dir = if (self.project_for_path(abs_path)) |match|
            abs_path[0 .. abs_path.len - match.rel_path.len - 1]
        else
            "";
        editorconfig.send(.{ from.instance_id(), cbor.Raw{ .bytes = m.buf }, project_dir }) catch |e| self.logger.err("editorconfig", e);
    }

    fn shutdown_editorconfig(self: *Process) void {
        var editorconfig = self.editorconfig orelse return;
        self.editorconfig = null;
        editorconfig.send(.{"shutdown"}) catch {};
        editorconfig.deinit();
    }

    fn shutdown_file_store(self: *Process) void {
        var file_store = self.file_store orelse return;
        self.file_store = null;
        file_store.send(.{"shutdown"}) catch {};
        file_store.deinit();
    }

    fn project_for_path(self: *Process, abs_path: []const u8) ?struct { project: *Project, rel_path: []const u8 } {
        var it = self.projects.iterator();
        while (it.next()) |entry| {
            const dir = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, abs_path, dir)) continue;
            if (abs_path.len <= dir.len or abs_path[dir.len] != std.fs.path.sep) continue;
            return .{ .project = entry.value_ptr.*, .rel_path = abs_path[dir.len + 1 ..] };
        }
        return null;
    }

    fn handle_file_store_mtime(self: *Process, abs_path: []const u8, mtime_high: i64, mtime_low: i64) void {
        if (mtime_high == 0 and mtime_low == 0) return;
        const match = self.project_for_path(abs_path) orelse return;
        const mtime = (@as(i128, @intCast(mtime_high)) << 64) | @as(i128, @intCast(mtime_low));
        match.project.set_fs_mtime(match.rel_path, mtime);
    }

    fn handle_vcs_watch_event(self: *Process, abs_path: []const u8) void {
        var it = self.repos.valueIterator();
        while (it.next()) |repo| if (repo.*.owns_vcs_path(abs_path))
            repo.*.vcs_changed();
    }

    fn process_repo_response(self: *Process, repo_ref: usize, m: tp.message) void {
        const repo: *Repo = @ptrFromInt(repo_ref);
        repo.process_git_response(self.parent.ref(), m) catch |e| self.logger.err("git", e);
    }

    /// the innermost open repository that contains abs_path
    fn repo_for_path(self: *Process, abs_path: []const u8) ?*Repo {
        var found: ?*Repo = null;
        var it = self.repos.valueIterator();
        while (it.next()) |repo| if (is_in_dir(abs_path, repo.*.root)) {
            if (found == null or repo.*.root.len > found.?.root.len) found = repo.*;
        };
        return found;
    }

    fn repo_path_changed(self: *Process, abs_path: []const u8) void {
        if (self.repo_for_path(abs_path)) |repo| repo.path_changed(abs_path);
    }

    fn should_watch_worktree(self: *Process, repo_root: []const u8) bool {
        if (self.is_non_indexed(repo_root) and !self.watch_non_indexed) return false;
        return !self.is_watched_by_project(repo_root);
    }

    fn is_watched_by_project(self: *Process, dir: []const u8) bool {
        var it = self.projects.valueIterator();
        while (it.next()) |project| if (project.*.watcher != null and is_in_dir(dir, project.*.name)) return true;
        return false;
    }

    fn is_in_dir(path: []const u8, dir: []const u8) bool {
        if (!std.mem.startsWith(u8, path, dir)) return false;
        return path.len == dir.len or std.fs.path.isSep(path[dir.len]);
    }

    fn repo_status_done(self: *Process, repo: *const Repo) void {
        var it = self.projects.valueIterator();
        while (it.next()) |project| if (project.*.repo == repo)
            project.*.repo_done(self.parent.ref()) catch |e| self.logger.err("repo_done", e);
    }

    fn discover_project_repo(self: *Process, project: *Project) void {
        self.discover_repo(project.name, .{ .project = @intFromPtr(project) }) catch |e| {
            self.logger.err("git-discover", e);
            project.set_repo(self.parent.ref(), null) catch {};
        };
    }

    fn discover_repo(self: *Process, path: []const u8, waiter_: RepoWaiter) (git.Error || error{FileNotFound})!void {
        var waiter = waiter_;
        errdefer waiter.deinit(self.allocator);
        const dir = try discovery_dir(self.allocator, path);
        if (self.repo_dirs.get(dir)) |repo| {
            self.allocator.free(dir);
            return self.resolve_waiter(&waiter, repo);
        }
        for (self.repo_discoveries.items) |discovery| if (std.mem.eql(u8, discovery.dir, dir)) {
            self.allocator.free(dir);
            return discovery.waiters.append(self.allocator, waiter);
        };
        const discovery = self.allocator.create(RepoDiscovery) catch |e| {
            self.allocator.free(dir);
            return e;
        };
        discovery.* = .{ .dir = dir };
        errdefer {
            discovery.waiters.clearRetainingCapacity();
            discovery.deinit(self.allocator);
        }
        try discovery.waiters.append(self.allocator, waiter);
        try self.repo_discoveries.append(self.allocator, discovery);
        errdefer _ = self.repo_discoveries.pop();
        return git.discover(@intFromPtr(discovery), dir) catch |e| switch (e) {
            error.GitNotFound => self.repo_discovery_done(discovery, -1),
            else => e,
        };
    }

    /// the nearest directory that exists, with symlinks resolved
    fn discovery_dir(allocator: std.mem.Allocator, path: []const u8) error{ OutOfMemory, FileNotFound }![]const u8 {
        var dir = path;
        while (!root.is_directory(dir)) dir = std.fs.path.dirname(dir) orelse return error.FileNotFound;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().realPathFile(root.get_io(), dir, &path_buf) catch return error.FileNotFound;
        return allocator.dupe(u8, path_buf[0..len]);
    }

    fn repo_discovery_done(self: *Process, discovery: *RepoDiscovery, exit_code: i64) void {
        const idx = std.mem.indexOfScalar(*RepoDiscovery, self.repo_discoveries.items, discovery) orelse return;
        _ = self.repo_discoveries.swapRemove(idx);
        defer discovery.deinit(self.allocator);
        const lines = discovery.lines.items;
        const repo: ?*Repo = if (exit_code == 0 and lines.len >= 3) self.open_repo(.{
            .root = lines[0],
            .git_dir = lines[1],
            .git_common_dir = lines[2],
            .superproject = if (lines.len > 3) lines[3] else null,
        }) catch |e| blk: {
            self.logger.err("open_repo", e);
            break :blk null;
        } else null;
        self.cache_repo_dir(discovery.dir, repo) catch |e| self.logger.err("git-discover", e);
        for (discovery.waiters.items) |*waiter| self.resolve_waiter(waiter, repo);
        discovery.waiters.clearRetainingCapacity();
    }

    fn resolve_waiter(self: *Process, waiter: *RepoWaiter, repo: ?*Repo) void {
        defer waiter.deinit(self.allocator);
        switch (waiter.*) {
            .project => |project_ref| self.link_repo(project_ref, repo),
            .file => |*request| self.run_file_request(request, repo),
            .hold => |path| if (repo) |r| if (self.open_files.getPtr(path)) |held| if (held.* == null) {
                held.* = r;
                r.hold(self.should_watch_worktree(r.root));
            },
            .reply => |reply| if (repo) |r| {
                reply.to.send(.{ "PRJ", "vcs_repo", reply.path, r.root }) catch {};
            } else {
                reply.to.send(.{ "PRJ", "vcs_repo", reply.path, null }) catch {};
            },
        }
    }

    fn cache_repo_dir(self: *Process, dir: []const u8, repo: ?*Repo) error{OutOfMemory}!void {
        const gop = try self.repo_dirs.getOrPut(self.allocator, dir);
        if (!gop.found_existing) gop.key_ptr.* = self.allocator.dupe(u8, dir) catch |e| {
            _ = self.repo_dirs.remove(dir);
            return e;
        };
        gop.value_ptr.* = repo;
    }

    fn uncache_repo_dir(self: *Process, dir: []const u8) void {
        const kv = self.repo_dirs.fetchRemove(dir) orelse return;
        self.allocator.free(kv.key);
    }

    fn link_repo(self: *Process, project_ref: usize, repo: ?*Repo) void {
        const project = self.project_from_ref(project_ref) orelse return;
        if (project.repo != repo) {
            if (repo) |r| r.hold(false); // the project watcher covers the project
            if (project.repo) |old| old.release();
        }
        project.set_repo(self.parent.ref(), repo) catch |e| self.logger.err("set_repo", e);
    }

    fn open_repo(self: *Process, discovery: Repo.Discovery) error{OutOfMemory}!*Repo {
        if (self.repos.get(discovery.root)) |repo| return repo;
        const repo = try self.allocator.create(Repo);
        errdefer self.allocator.destroy(repo);
        repo.* = try Repo.init(self.allocator, discovery);
        errdefer repo.deinit();
        try self.repos.put(self.allocator, repo.root, repo);
        return repo;
    }

    fn handle_file_watch_rename(self: *Process, abs_from: []const u8, abs_to: []const u8, object_type: file_watcher.ObjectType) void {
        const src = self.project_for_path(abs_from);
        const dst = self.project_for_path(abs_to);
        self.repo_path_changed(abs_from);
        self.repo_path_changed(abs_to);

        if (object_type == .dir) {
            if (src) |s| s.project.ignore_subtree_removed(s.rel_path);
            if (dst) |d| d.project.ignore_subtree_removed(d.rel_path);
            if (src) |s| if (dst) |d| if (s.project == d.project) {
                s.project.subtree_renamed(s.rel_path, d.rel_path) catch |e|
                    self.logger.err("file_watcher.subtree_renamed", e);
            };
            if (src == null and dst == null)
                self.parent.send(.{ "FW", "rename", abs_from, abs_to, object_type }) catch {};
            return;
        }

        // before any ignore test: an ignore file may itself be ignored
        if (src) |s| if (s.project.is_ignore_file(s.rel_path)) ignore_changed(s);
        if (dst) |d| if (d.project.is_ignore_file(d.rel_path)) ignore_changed(d);

        if (src) |s| {
            if (dst) |d| {
                if (s.project == d.project) {
                    if (d.project.is_ignored(d.rel_path, .file)) {
                        s.project.file_deleted(s.rel_path);
                    } else {
                        s.project.file_renamed(s.rel_path, d.rel_path) catch |e| self.logger.err("file_watcher.file_renamed", e);
                    }
                } else {
                    s.project.file_deleted(s.rel_path);
                    if (!d.project.is_ignored(d.rel_path, .file))
                        d.project.file_added(d.rel_path) catch |e| self.logger.err("file_watcher.file_added", e);
                }
            } else {
                s.project.file_deleted(s.rel_path);
            }
        } else if (dst) |d| {
            if (!d.project.is_ignored(d.rel_path, .file))
                d.project.file_added(d.rel_path) catch |e| self.logger.err("file_watcher.file_added", e);
        } else {
            self.parent.send(.{ "FW", "rename", abs_from, abs_to, object_type }) catch {};
        }
    }

    fn handle_file_watch_event(self: *Process, abs_path: []const u8, event_type: file_watcher.EventType, object_type: file_watcher.ObjectType) void {
        const match = self.project_for_path(abs_path) orelse {
            self.parent.send(.{ "FW", "change", abs_path, event_type, object_type }) catch {};
            return;
        };
        self.repo_path_changed(abs_path);

        if (object_type == .dir) {
            if (event_type == .deleted) {
                match.project.ignore_subtree_removed(match.rel_path);
                match.project.subtree_deleted(match.rel_path);
            }
            return;
        }

        // an ignore file still invalidates the ruleset even when it is itself
        // excluded, as .git/info/exclude always is
        if (match.project.is_ignore_file(match.rel_path))
            ignore_changed(match);
        if (event_type == .created and match.project.is_ignored(match.rel_path, .file))
            return;

        switch (event_type) {
            .created => match.project.file_added(match.rel_path) catch |e| self.logger.err("file_watcher.file_added", e),
            .modified => match.project.file_modified(match.rel_path),
            .deleted => match.project.file_deleted(match.rel_path),
            .closed => {}, // filtered by the file_watcher actor
        }
    }

    fn ignore_changed(match: anytype) void {
        match.project.ignore_changed(match.rel_path);
        if (match.project.watcher) |watcher| watcher.ignore_changed(
            match.project.name,
            std.fs.path.dirname(match.rel_path) orelse "",
        ) catch {};
    }

    fn open(self: *Process, project_directory: []const u8) (SpawnError || std.Io.Dir.OpenError)!void {
        var it = self.projects.valueIterator();
        while (it.next()) |project| project.*.active = false;
        if (self.projects.get(project_directory)) |project| {
            project.active = true;
            project.last_used = @as(i128, root.get_now().toNanoseconds());
            self.logger.print("switched to: {s}", .{project_directory});
        } else {
            const no_index = self.is_non_indexed(project_directory);
            if (no_index)
                self.logger.print("opening: {s} (no index)", .{project_directory})
            else
                self.logger.print("opening: {s}", .{project_directory});
            const project = try self.allocator.create(Project);
            project.* = try Project.init(self.allocator, project_directory, self.parent.ref(), .{
                .no_index = no_index,
                .watch_non_indexed = self.watch_non_indexed,
            });
            try self.projects.put(self.allocator, try self.allocator.dupe(u8, project_directory), project);
            if (self.ensure_file_store()) |file_store| {
                project.file_store = file_store.clone();
            } else |e| self.logger.err("file_store", e);
            self.restore_project(project) catch |e| self.logger.err("restore_project", e);
            project.active = true;
            project.query_git();
        }
    }

    fn load_settings(self: *Process) void {
        const conf, const bufs = root.read_config(config, self.allocator);
        defer root.free_config(self.allocator, bufs);

        self.watch_non_indexed = conf.watch_non_indexed_projects;

        var list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (list.items) |dir| self.allocator.free(dir);
            list.deinit(self.allocator);
        }
        for (conf.non_indexed_projects) |entry| {
            const expanded = expand_env(self.allocator, entry) catch continue orelse continue;
            list.append(self.allocator, expanded) catch {
                self.allocator.free(expanded);
                break;
            };
        }
        self.non_indexed = list.toOwnedSlice(self.allocator) catch &.{};
    }

    fn is_non_indexed(self: *Process, project_directory: []const u8) bool {
        for (self.non_indexed) |dir|
            if (same_directory(project_directory, dir)) return true;
        return false;
    }

    fn close(self: *Process, project_directory: []const u8) error{}!void {
        if (self.projects.fetchRemove(project_directory)) |kv| {
            self.allocator.free(kv.key);
            if (kv.value.repo) |repo| repo.release();
            self.persist_project(kv.value) catch {};
            kv.value.deinit();
            self.allocator.destroy(kv.value);
            self.logger.print("closed: {s}", .{project_directory});
        }
    }

    fn handle_lsp_terminated(self: *Process, from: tp.pid_ref, project_directory: []const u8, language_server: []const u8) (ProjectError || Project.StartLspError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.handle_lsp_terminated(from, language_server);
    }

    fn handle_lsp_not_found(self: *Process, project_directory: []const u8, language_server: []const u8) void {
        if (self.projects.get(project_directory)) |project|
            project.handle_lsp_not_found(language_server);
    }

    fn restart_language_server(self: *Process, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.StartLspError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.restart_language_server_for_file(file_path);
    }

    fn request_n_most_recent_file(self: *Process, from: tp.pid_ref, project_directory: []const u8, n: usize) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.request_n_most_recent_file(from, n);
    }

    fn request_recent_files(self: *Process, from: tp.pid_ref, project_directory: []const u8, max: usize) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.request_recent_files(from, max);
    }

    fn request_sync_with_vcs(self: *Process, _: tp.pid_ref, project_directory: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        self.uncache_repo_dir(project.name);
        return project.query_git();
    }

    fn request_vcs_status_files(self: *Process, from: tp.pid_ref, repo_root: []const u8) (RepoError || Project.RequestError)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        return repo.request_vcs_status_files(from);
    }

    fn request_recent_projects(self: *Process, from: tp.pid_ref, active_project: []const u8) (ProjectError || Project.RequestError || OutOfMemoryError || cbor.Error)!void {
        var recent_projects: std.ArrayList(RecentProject) = .empty;
        defer recent_projects.deinit(self.allocator);
        self.load_recent_projects(&recent_projects) catch {};
        for (recent_projects.items) |*recent_project| {
            if (std.mem.eql(u8, active_project, recent_project.name)) {
                recent_project.last_used = std.math.maxInt(i128);
                break;
            }
        } else {
            (try recent_projects.addOne(self.allocator)).* = .{
                .name = try self.allocator.dupe(u8, active_project),
                .last_used = std.math.maxInt(i128),
            };
        }
        var iter = self.projects.iterator();
        while (iter.next()) |item| {
            for (recent_projects.items) |*recent_project| {
                if (std.mem.eql(u8, item.value_ptr.*.name, recent_project.name)) {
                    recent_project.last_used = item.value_ptr.*.last_used;
                    break;
                }
            } else {
                (try recent_projects.addOne(self.allocator)).* = .{
                    .name = try self.allocator.dupe(u8, item.value_ptr.*.name),
                    .last_used = item.value_ptr.*.last_used,
                };
            }
        }
        self.sort_projects_by_last_used(&recent_projects);
        var message: std.Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        const writer = &message.writer;
        try cbor.writeArrayHeader(writer, 3);
        try cbor.writeValue(writer, "PRJ");
        try cbor.writeValue(writer, "recent_projects");
        try cbor.writeArrayHeader(writer, recent_projects.items.len);
        for (recent_projects.items) |project| {
            try cbor.writeArrayHeader(writer, 2);
            try cbor.writeValue(writer, project.name);
            try cbor.writeValue(writer, if (self.projects.get(project.name)) |_| true else false);
            self.allocator.free(project.name);
        }
        from.send_raw(.{ .buf = message.written() }) catch |e| {
            std.log.err("send recent_projects failed: {t}", .{e});
            return;
        };
        self.logger.print("{d} projects found", .{recent_projects.items.len});
    }

    fn query_recent_files(self: *Process, from: tp.pid_ref, project_directory: []const u8, max: usize, query: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        const start_time = root.get_now().toMilliseconds();
        const matched = try project.query_recent_files(from, max, query);
        const query_time = root.get_now().toMilliseconds() - start_time;
        if (query_time > 250)
            self.logger.print("query \"{s}\" matched {d}/{d} in {d} ms", .{ query, matched, project.files.items.len, query_time });
    }

    fn request_path_files(self: *Process, from: tp.pid_ref, project_directory: []const u8, max: usize, path: []const u8) (ProjectError || SpawnError || std.Io.Dir.OpenError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try request_path_files_async(self.allocator, from, project, max, expand_home(self.allocator, &buf, path));
    }

    fn request_repositories(self: *Process, from: tp.pid_ref) (std.Io.Writer.Error || error{Exit})!void {
        var message: std.Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        try cbor.writeArrayHeader(&message.writer, self.repos.count());
        var i = self.repos.valueIterator();
        while (i.next()) |repo| try repo.*.write_info(&message.writer, self.is_watched_by_project(repo.*.root));
        try from.send_raw(.{ .buf = message.written() });
    }

    fn request_open_projects(self: *Process, from: tp.pid_ref) (OutOfMemoryError || std.Io.Writer.Error || error{Exit})!void {
        var projects: std.ArrayList(RecentProject) = .empty;
        defer projects.deinit(self.allocator);
        var i = self.projects.valueIterator();
        while (i.next()) |project| try projects.append(self.allocator, .{ .name = project.*.name, .last_used = project.*.last_used });
        self.sort_projects_by_last_used(&projects);
        var message: std.Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        try cbor.writeArrayHeader(&message.writer, projects.items.len);
        for (projects.items) |project| try cbor.writeValue(&message.writer, project.name);
        try from.send_raw(.{ .buf = message.written() });
    }

    fn request_language_servers(self: *Process, from: tp.pid_ref) (std.Io.Writer.Error || error{Exit})!void {
        var message: std.Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        var count: usize = 0;
        var i = self.projects.iterator();
        while (i.next()) |entry| count += entry.value_ptr.*.count_language_servers();
        try cbor.writeArrayHeader(&message.writer, count);
        i = self.projects.iterator();
        while (i.next()) |entry| try entry.value_ptr.*.write_language_servers(&message.writer);
        try from.send_raw(.{ .buf = message.written() });
    }

    fn request_tasks(self: *Process, from: tp.pid_ref, project_directory: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.request_tasks(from);
    }

    fn add_task(self: *Process, project_directory: []const u8, task: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.add_task(task);
    }

    fn delete_task(self: *Process, project_directory: []const u8, task: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.delete_task(task);
    }

    fn request_vcs_status(self: *Process, from: tp.pid_ref, repo_root: []const u8) RepoError!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        repo.request_vcs_status(from);
    }

    fn request_vcs_update_index(self: *Process, _: tp.pid_ref, repo_root: []const u8, update: VcsIndexUpdate, paths_cbor: []const u8) (RepoError || Project.RequestError || cbor.Error)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(self.allocator);
        var iter = paths_cbor;
        var len = try cbor.decodeArrayHeader(&iter);
        while (len > 0) : (len -= 1) {
            var path: []const u8 = undefined;
            if (!try cbor.matchString(&iter, &path)) return error.InvalidVcsUpdateIndexRequest;
            try paths.append(self.allocator, path);
        }
        try repo.request_vcs_update_index(update, paths.items);
    }

    fn request_vcs_apply_patch(self: *Process, _: tp.pid_ref, repo_root: []const u8, update: VcsIndexUpdate, patch: []const u8) (RepoError || Project.RequestError)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        try repo.request_vcs_apply_patch(update, patch);
    }

    fn request_vcs_diff(self: *Process, _: tp.pid_ref, repo_root: []const u8, file_path: []const u8, orig_path: []const u8, mode: VcsDiffMode, context_lines: usize) (RepoError || Project.RequestError)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        try repo.request_vcs_diff(file_path, orig_path, mode, context_lines);
    }

    fn request_vcs_hunk_headers(self: *Process, _: tp.pid_ref, repo_root: []const u8, file_path: []const u8, mode: VcsDiffMode) (RepoError || Project.RequestError)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        try repo.request_vcs_hunk_headers(file_path, mode);
    }

    fn request_vcs_first_change(self: *Process, _: tp.pid_ref, repo_root: []const u8, file_path: []const u8, staged: bool) (RepoError || Project.RequestError)!void {
        const repo = self.repos.get(repo_root) orelse return error.NoRepo;
        try repo.request_vcs_first_change(file_path, staged);
    }

    fn vcs_file_open(self: *Process, file_path: []const u8) (git.Error || error{FileNotFound})!void {
        const abs_path = try resolve_file_path(self.allocator, "", file_path);
        const gop = self.open_files.getOrPut(self.allocator, abs_path) catch |e| {
            self.allocator.free(abs_path);
            return e;
        };
        if (gop.found_existing) return self.allocator.free(abs_path);
        gop.value_ptr.* = null;
        try self.discover_repo(abs_path, .{ .hold = try self.allocator.dupe(u8, abs_path) });
    }

    fn vcs_file_close(self: *Process, file_path: []const u8) error{OutOfMemory}!void {
        const abs_path = try resolve_file_path(self.allocator, "", file_path);
        defer self.allocator.free(abs_path);
        const kv = self.open_files.fetchRemove(abs_path) orelse return;
        self.allocator.free(kv.key);
        if (kv.value) |repo| repo.release();
    }

    fn request_vcs_repo(self: *Process, from: tp.pid_ref, project_directory: []const u8, path: []const u8, refresh: bool) (ProjectError || git.Error || error{FileNotFound})!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        const abs_path = if (std.fs.path.isAbsolute(path))
            try self.allocator.dupe(u8, path)
        else
            try std.fs.path.join(self.allocator, &.{ project.name, path });
        defer self.allocator.free(abs_path);
        if (refresh) {
            const dir = try discovery_dir(self.allocator, abs_path);
            defer self.allocator.free(dir);
            self.uncache_repo_dir(dir);
        }
        const reply_path = try self.allocator.dupe(u8, path);
        try self.discover_repo(abs_path, .{ .reply = .{ .to = from.clone(), .path = reply_path } });
    }

    /// runs a per-file request in the repository of the file, or sends the reply for a file outside any repository
    fn request_file(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: FileRequest.Args) void {
        self.request_file_in_repo(from, project_directory, args) catch |e| {
            self.logger.err("request_file", e);
            self.reply_file_request(from, args);
        };
    }

    fn request_file_in_repo(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: FileRequest.Args) (ProjectError || git.Error || error{FileNotFound})!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        const request = try FileRequest.init(self.allocator, from, project.name, args);
        return self.discover_repo(request.abs_path, .{ .file = request });
    }

    /// absolute, with symlinks in the directory resolved, as git reports paths
    fn resolve_file_path(allocator: std.mem.Allocator, project_directory: []const u8, file_path: []const u8) error{OutOfMemory}![]const u8 {
        const abs_path = if (std.fs.path.isAbsolute(file_path))
            try allocator.dupe(u8, file_path)
        else
            try std.fs.path.join(allocator, &.{ project_directory, file_path });
        const dir = std.fs.path.dirname(abs_path) orelse return abs_path;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().realPathFile(root.get_io(), dir, &path_buf) catch return abs_path;
        if (std.mem.eql(u8, dir, path_buf[0..len])) return abs_path;
        defer allocator.free(abs_path);
        return std.fs.path.join(allocator, &.{ path_buf[0..len], std.fs.path.basename(abs_path) });
    }

    fn reply_file_request(self: *Process, to: tp.pid_ref, args: FileRequest.Args) void {
        switch (args.kind) {
            .vcs_id => self.parent.send(.{ "PRJ", "vcs_id", args.path, null }) catch {},
            .vcs_content => self.parent.send(.{ "PRJ", "vcs_content", args.path, args.vcs_id, null }) catch {},
            .vcs_file_state => to.send(.{ "PRJ", "vcs_file_state", args.id, VcsFileState.unversioned }) catch {},
        }
    }

    fn run_file_request(self: *Process, request: *const FileRequest, repo_: ?*Repo) void {
        const repo = repo_ orelse return self.reply_file_request(request.to.ref(), request.args);
        const args = request.args;
        const result = switch (args.kind) {
            .vcs_id => repo.request_vcs_id(request.abs_path, args.path),
            .vcs_content => repo.request_vcs_content(args.path, args.vcs_id),
            .vcs_file_state => repo.request_vcs_file_state(request.to.ref(), args.id, request.abs_path),
        };
        result catch |e| {
            self.logger.err("request_file", e);
            self.reply_file_request(request.to.ref(), args);
        };
    }

    fn request_vcs_blame(self: *Process, _: tp.pid_ref, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.RequestError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        try project.request_vcs_blame(file_path);
    }

    fn did_open(self: *Process, project_directory: []const u8, file_path: []const u8, file_type: []const u8, language_server: []const u8, language_server_options: []const u8, language_server_settings: []const u8, language_server_protocol: file_type_config.ProtocolLevel, version: usize, hash: EditSet.Hash, text: []const u8) (ProjectError || Project.StartLspError || CallError || cbor.Error)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".did_open" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.did_open(self.parent.ref(), file_path, file_type, language_server, language_server_options, language_server_settings, language_server_protocol, version, hash, text);
    }

    fn did_change(self: *Process, project_directory: []const u8, file_path: []const u8, version: usize, hash: EditSet.Hash, edit_set: cbor.Raw) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".did_change" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.did_change(file_path, version, hash, edit_set);
    }

    fn did_change_full(self: *Process, project_directory: []const u8, file_path: []const u8, version: usize, hash: EditSet.Hash, text: []const u8) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".did_change" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.did_change_full(file_path, version, hash, text);
    }

    fn did_save(self: *Process, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".did_save" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.did_save(file_path);
    }

    fn file_deleted(self: *Process, project_directory: []const u8, file_path: []const u8) ProjectError!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        project.file_deleted(file_path);
    }

    fn did_close(self: *Process, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".did_close" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.did_close(file_path);
    }

    fn goto_definition(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".goto_definition" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.goto_definition(from, args);
    }

    fn goto_declaration(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".goto_declaration" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.goto_declaration(from, args);
    }

    fn goto_implementation(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".goto_implementation" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.goto_implementation(from, args);
    }

    fn goto_type_definition(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".goto_type_definition" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.goto_type_definition(from, args);
    }

    fn references(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".references" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.references(from, args);
    }

    fn highlight_references(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.SendGotoRequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".highlight_references" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.highlight_references(from, args);
    }

    fn symbols(self: *Process, from: tp.pid_ref, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.SymbolInformationError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".symbols" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.symbols(from, file_path);
    }

    fn completion(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation, token: u32) (ProjectError || Project.CompletionError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".completion" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.completion(from, args, token);
    }

    fn completion_resolve(self: *Process, from: tp.pid_ref, project_directory: []const u8, file_path: []const u8, token: u32, item: []const u8) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".completion_resolve" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.completion_resolve(from, file_path, token, item);
    }

    fn code_actions(self: *Process, from: tp.pid_ref, project_directory: []const u8, file_path: []const u8, range: Project.Range, only: []const u8, trigger: CodeActionTrigger, token: u32) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".code_actions" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.code_actions(from, file_path, range, only, trigger, token);
    }

    fn apply_code_action(self: *Process, from: tp.pid_ref, project_directory: []const u8, file_path: []const u8, action: []const u8) (ProjectError || Project.StartLspError || Project.CodeActionError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.apply_code_action(from, file_path, action);
    }

    fn execute_command(self: *Process, project_directory: []const u8, language_server: []const u8, command: []const u8) (ProjectError || Project.LspError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.execute_command(language_server, command);
    }

    fn apply_edit_response(self: *Process, project_directory: []const u8, language_server: []const u8, cbor_id: []const u8, result: ApplyEditResult, reason: []const u8) (ProjectError || Project.LspError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.apply_edit_response(language_server, cbor_id, result, reason);
    }

    fn rename_symbol(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.GetLineOfFileError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".rename_symbol" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.rename_symbol(from, args);
    }

    fn hover(self: *Process, from: tp.pid_ref, project_directory: []const u8, args: *const SourceLocation) (ProjectError || Project.StartLspError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".hover" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.hover(from, args);
    }

    fn get_mru_position(self: *Process, from: tp.pid_ref, project_directory: []const u8, file_path: []const u8) (ProjectError || Project.RequestError)!void {
        const frame = tracy.initZone(@src(), .{ .name = module_name ++ ".get_mru_position" });
        defer frame.deinit();
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.get_mru_position(from, file_path);
    }

    fn update_mru(self: *Process, project_directory: []const u8, args: *const SourceLocation) (ProjectError || OutOfMemoryError)!void {
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return project.update_mru(args);
    }

    fn dispatch_notify(self: *Process, project_directory: []const u8, language_server: []const u8, method: []const u8, params_cb: []const u8) (ProjectError || Project.DiagnosticError || Project.LogMessageError || cbor.JsonEncodeError)!void {
        _ = language_server;
        const project = self.projects.get(project_directory) orelse return error.NoProject;
        return if (std.mem.eql(u8, method, "textDocument/publishDiagnostics"))
            project.publish_diagnostics(self.parent.ref(), params_cb)
        else if (std.mem.eql(u8, method, "window/showMessage"))
            project.show_message(params_cb)
        else if (std.mem.eql(u8, method, "window/logMessage"))
            project.log_message(params_cb)
        else
            project.show_notification(method, params_cb);
    }

    fn dispatch_request(self: *Process, from: tp.pid_ref, project_directory: []const u8, language_server: []const u8, method: []const u8, cbor_id: []const u8, params_cb: []const u8) (ProjectError || Project.LspError || cbor.Error || cbor.JsonEncodeError || UnsupportedError)!void {
        const project = if (self.projects.get(project_directory)) |p| p else return error.NoProject;
        return if (std.mem.eql(u8, method, "client/registerCapability"))
            project.register_capability(from, cbor_id, params_cb)
        else if (std.mem.eql(u8, method, "workspace/applyEdit"))
            project.apply_edit(from, self.parent.ref(), language_server, cbor_id, params_cb)
        else if (std.mem.eql(u8, method, "workspace/configuration"))
            project.workspace_configuration(from, language_server, cbor_id, params_cb)
        else if (std.mem.eql(u8, method, "window/workDoneProgress/create"))
            project.workDoneProgress_create(from, cbor_id, params_cb)
        else {
            const params = try cbor.toJsonAlloc(self.allocator, params_cb);
            defer self.allocator.free(params);
            if (tp.env.get().is("lsp_verbose"))
                self.logger.print("unsupported LSP request: {s} -> {s}", .{ method, params });
            project.unsupported_lsp_request(from, cbor_id, method) catch {};
        };
    }

    fn persist_projects(self: *Process) void {
        var i = self.projects.iterator();
        while (i.next()) |p| self.persist_project(p.value_ptr.*) catch {};
    }

    fn persist_project(self: *Process, project: *Project) !void {
        const no_persist = tp.env.get().is("no-persist");
        if (no_persist and !project.persistent) return;
        tp.trace(tp.channel.debug, .{ "persist_project", project.name });
        self.logger.print("saving: {s}", .{project.name});
        const file_name = try get_project_state_file_path(self.allocator, project);
        defer self.allocator.free(file_name);
        const io = root.get_io();
        var file = try std.Io.Dir.createFileAbsolute(io, file_name, .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        defer writer.flush() catch {};
        try project.write_state(&writer.interface);
    }

    fn restore_project(self: *Process, project: *Project) !void {
        tp.trace(tp.channel.debug, .{ "restore_project", project.name });
        const file_name = try get_project_state_file_path(self.allocator, project);
        defer self.allocator.free(file_name);
        const io = root.get_io();
        var file = std.Io.Dir.openFileAbsolute(io, file_name, .{ .mode = .read_only }) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer file.close(io);
        const stat = try file.stat(io);
        var buffer = try self.allocator.alloc(u8, @intCast(stat.size));
        defer self.allocator.free(buffer);
        const size = try file.readPositionalAll(io, buffer, 0);
        try project.restore_state(buffer[0..size]);
    }

    fn get_project_state_file_path(allocator: std.mem.Allocator, project: *Project) ![]const u8 {
        const path = project.name;
        var stream: std.Io.Writer.Allocating = .init(allocator);
        defer stream.deinit();
        const writer = &stream.writer;
        _ = try writer.write(try root.get_state_dir(null));
        _ = try writer.writeByte(std.fs.path.sep);
        _ = try writer.write("projects");
        _ = try writer.writeByte(std.fs.path.sep);
        std.Io.Dir.createDirAbsolute(root.get_io(), stream.written(), .default_dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        try root.encode_path_to_filename(writer, path);
        return stream.toOwnedSlice();
    }

    fn load_recent_projects(self: *Process, recent_projects: *std.ArrayList(RecentProject)) !void {
        var path: std.Io.Writer.Allocating = .init(self.allocator);
        defer path.deinit();
        const writer = &path.writer;
        _ = try writer.write(try root.get_state_dir(null));
        _ = try writer.writeByte(std.fs.path.sep);
        _ = try writer.write("projects");

        const io = root.get_io();
        var dir = try std.Io.Dir.cwd().openDir(io, path.written(), .{ .iterate = true });
        defer dir.close(io);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            try self.read_project_name(path.written(), entry.name, recent_projects);
        }
    }

    fn read_project_name(
        self: *Process,
        state_dir: []const u8,
        file_path: []const u8,
        recent_projects: *std.ArrayList(RecentProject),
    ) !void {
        var path: std.Io.Writer.Allocating = .init(self.allocator);
        defer path.deinit();
        const writer = &path.writer;
        _ = try writer.write(state_dir);
        _ = try writer.writeByte(std.fs.path.sep);
        _ = try writer.write(file_path);

        const io = root.get_io();
        var file = try std.Io.Dir.openFileAbsolute(io, path.written(), .{ .mode = .read_only });
        defer file.close(io);
        const stat = try file.stat(io);
        const buffer = try self.allocator.alloc(u8, @intCast(stat.size));
        defer self.allocator.free(buffer);
        _ = try file.readPositionalAll(io, buffer, 0);

        var iter: []const u8 = buffer;
        var name: []const u8 = undefined;
        if (cbor.matchValue(&iter, tp.extract(&name)) catch return)
            (try recent_projects.addOne(self.allocator)).* = .{ .name = try self.allocator.dupe(u8, name), .last_used = @as(i128, stat.mtime.nanoseconds) };
    }

    fn sort_projects_by_last_used(_: *Process, recent_projects: *std.ArrayList(RecentProject)) void {
        const less_fn = struct {
            fn less_fn(_: void, lhs: RecentProject, rhs: RecentProject) bool {
                return lhs.last_used > rhs.last_used;
            }
        }.less_fn;
        std.mem.sort(RecentProject, recent_projects.items, {}, less_fn);
    }

    fn project_from_ref(self: *const Process, project_ref: usize) ?*Project {
        var iter = self.projects.valueIterator();
        while (iter.next()) |project| if (@intFromPtr(project.*) == project_ref)
            return project.*;
        return null;
    }
};

fn request_path_files_async(a_: std.mem.Allocator, parent_: tp.pid_ref, project_: *Project, max_: usize, path_: []const u8) (SpawnError || std.Io.Dir.OpenError)!void {
    return struct {
        allocator: std.mem.Allocator,
        project_name: []const u8,
        path: []const u8,
        parent: tp.pid,
        max: usize,
        dir: std.Io.Dir,

        const path_files = @This();
        const Receiver = tp.Receiver(*path_files);

        fn spawn_link(allocator: std.mem.Allocator, parent: tp.pid_ref, project: *Project, max: usize, path: []const u8) (SpawnError || std.Io.Dir.OpenError)!void {
            const self = try allocator.create(path_files);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .project_name = try allocator.dupe(u8, project.name),
                .path = try if (std.fs.path.isAbsolute(path))
                    allocator.dupe(u8, path)
                else
                    std.fs.path.join(allocator, &[_][]const u8{ project.name, path }),
                .parent = parent.clone(),
                .max = max,
                .dir = try std.Io.Dir.cwd().openDir(root.get_io(), self.path, .{ .iterate = true }),
            };
            const pid = try tp.spawn_link(allocator, self, path_files.start, module_name ++ ".path_files");
            pid.deinit();
        }

        fn start(self: *path_files) tp.result {
            errdefer self.deinit();
            const frame = tracy.initZone(@src(), .{ .name = "path_files scan" });
            defer frame.deinit();
            try self.parent.link();
            self.iterate() catch |e| return tp.exit_error(e, @errorReturnTrace());
            return tp.exit_normal();
        }

        fn deinit(self: *path_files) void {
            self.dir.close(root.get_io());
            self.allocator.free(self.path);
            self.allocator.free(self.project_name);
            self.parent.deinit();
        }

        fn iterate(self: *path_files) !void {
            iterateInner(self) catch |err| {
                self.parent.send(.{ "PRJ", "path_error", self.project_name, self.path, err }) catch {};
                return err;
            };
        }

        fn iterateInner(self: *path_files) !void {
            const io = root.get_io();
            var count: usize = 0;
            var iter = self.dir.iterateAssumeFirstIteration();
            while (try iter.next(io)) |entry| {
                const event_type = switch (entry.kind) {
                    .directory => "DIR",
                    .sym_link => "LINK",
                    .file => "FILE",
                    else => continue,
                };
                const default = file_type_config.default;
                const file_type, const icon, const color = switch (entry.kind) {
                    .directory => .{ "directory", file_type_config.folder_icon, default.color },
                    .sym_link, .file => Project.guess_path_file_type(self.path, entry.name),
                    else => .{ default.name, default.icon, default.color },
                };
                try self.parent.send(.{ "PRJ", "path_entry", self.project_name, self.path, event_type, entry.name, file_type, icon, color });
                count += 1;
                if (count >= self.max) break;
            }
            self.parent.send(.{ "PRJ", "path_done", self.project_name, self.path, count }) catch {};
        }
    }.spawn_link(a_, parent_, project_, max_, path_);
}

fn normalize_file_path_project(file_path: []const u8) []const u8 {
    const project = tp.env.get().str("project");
    return if (project.len == 0)
        file_path
    else if (project.len >= file_path.len)
        file_path
    else if (path_prefix_eql(project, file_path[0..project.len]) and file_path[project.len] == std.fs.path.sep)
        file_path[project.len + 1 ..]
    else
        file_path;
}

fn path_prefix_eql(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

pub fn normalize_file_path_dot_prefix(file_path: []const u8) []const u8 {
    if (file_path.len == 2 and file_path[0] == '.' and file_path[1] == std.fs.path.sep)
        return file_path;
    if (file_path.len >= 2 and file_path[0] == '.' and file_path[1] == std.fs.path.sep) {
        const file_path_ = file_path[2..];
        return if (file_path_.len > 1 and file_path_[0] == std.fs.path.sep)
            normalize_file_path_dot_prefix(file_path_[1..])
        else if (file_path_.len > 1)
            normalize_file_path_dot_prefix(file_path_)
        else
            file_path_;
    }
    return file_path;
}

pub fn normalize_file_path_windows(file_path_: []const u8, file_path_buf: []u8) []const u8 {
    var file_path = file_path_buf[0..file_path_.len];
    @memcpy(file_path, file_path_);
    for (file_path, 0..) |c, i| if (c == '/') {
        file_path[i] = '\\';
    };
    if (file_path.len >= 2 and file_path[1] == ':')
        file_path[0] = std.ascii.toUpper(file_path[0]);
    return file_path;
}

pub fn normalize_file_path(file_path: []const u8, file_path_buf: []u8) []const u8 {
    return normalize_file_path_dot_prefix(normalize_file_path_project(if (builtin.os.tag == .windows)
        normalize_file_path_windows(file_path, file_path_buf)
    else
        file_path));
}

pub fn abbreviate_home(buf: []u8, path: []const u8) []const u8 {
    const a = std.heap.c_allocator;
    if (builtin.os.tag == .windows) return abbreviate_home_windows(buf, path);
    if (!std.fs.path.isAbsolute(path)) return path;
    const homedir = root.get_init().environ_map.get("HOME") orelse return path;
    const homerelpath = std.fs.path.relative(a, "/", root.get_init().environ_map, homedir, path) catch return path;
    defer a.free(homerelpath);
    if (homerelpath.len == 0) {
        return "~";
    } else if (homerelpath.len > 3 and std.mem.eql(u8, homerelpath[0..3], "../")) {
        return path;
    } else if (homerelpath.len + 2 > buf.len) {
        return path;
    } else {
        buf[0] = '~';
        buf[1] = '/';
        @memcpy(buf[2 .. homerelpath.len + 2], homerelpath);
        return buf[0 .. homerelpath.len + 2];
    }
}

pub fn expand_home(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), file_path: []const u8) []const u8 {
    if (builtin.os.tag == .windows) return expand_home_windows(allocator, buf, file_path);
    if (file_path.len > 0 and file_path[0] == '~') {
        if (file_path.len > 1 and file_path[1] != std.fs.path.sep) return file_path;
        const homedir = root.get_init().environ_map.get("HOME") orelse return file_path;
        buf.appendSlice(allocator, homedir) catch return file_path;
        buf.append(allocator, std.fs.path.sep) catch return file_path;
        buf.appendSlice(allocator, file_path[2..]) catch return file_path;
        return buf.items;
    } else return file_path;
}

fn abbreviate_home_windows(buf: []u8, path: []const u8) []const u8 {
    const homedir = root.get_init().environ_map.get("USERPROFILE") orelse return path;
    const home = strip_trailing_separators(homedir);
    if (home.len == 0 or path.len < home.len) return path;
    if (!eql_path_windows(path[0..home.len], home)) return path;
    const rest = path[home.len..];
    if (rest.len == 0) return "~";
    if (!std.fs.path.isSep(rest[0])) return path;
    if (rest.len + 1 > buf.len) return path;
    std.mem.copyForwards(u8, buf[1 .. rest.len + 1], rest);
    buf[0] = '~';
    return buf[0 .. rest.len + 1];
}

fn expand_home_windows(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), file_path: []const u8) []const u8 {
    if (file_path.len == 0 or file_path[0] != '~') return file_path;
    if (file_path.len > 1 and !std.fs.path.isSep(file_path[1])) return file_path;
    const homedir = root.get_init().environ_map.get("USERPROFILE") orelse return file_path;
    const home = strip_trailing_separators(homedir);
    buf.appendSlice(allocator, home) catch return file_path;
    buf.appendSlice(allocator, file_path[1..]) catch return file_path;
    return buf.items;
}
