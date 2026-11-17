const std = @import("std");
const builtin = @import("builtin");

const optimize_deps: std.lang.Optimize = .fast;

const ShaderLang = enum { glsl410, hlsl5 };
var shader_sources_updated: std.EnumSet(ShaderLang) = .empty;
var crlf2lf_tool: ?*std.Build.Step.Compile = null;
var gen_version_info_tool: ?*std.Build.Step.Compile = null;
var lint_fmt_step: ?*std.Build.Step = null;

pub const Renderer = enum { terminal, gui, headless };

pub fn build(b: *std.Build) void {
    const flow_options: FlowOptions = .{
        .all_targets = b.option(bool, "all-targets", "Build all known good targets during release builds (default: no)") orelse false,
        .tracy_enabled = b.option(bool, "enable-tracy", "Enable tracy client library (default: no)") orelse false,
        .use_tree_sitter = b.option(bool, "use-tree-sitter", "Enable tree-sitter (default: yes)") orelse true,
        .strip = b.option(bool, "strip", "Disable debug information (default: no)") orelse false,
        .use_llvm = b.option(bool, "use-llvm", "Enable llvm backend (default: none)"),
        .pie = b.option(bool, "pie", "Produce an executable with position independent code (default: none)"),
        .renderer = b.option(Renderer, "renderer", "Renderer backend: terminal (default), gui, headless") orelse .terminal,
        .test_filters = b.option([]const []const u8, "test-filter", "Skip tests that do not match any filter") orelse &[0][]const u8{},
        .embed_emoji = b.option(bool, "embed-emoji", "Embed Noto Color Emoji as a built-in color glyph fallback (default: true)") orelse true,
        .install_tests = b.option(bool, "install-tests", "Install unit test executables (default: no)") orelse false,
    };

    const flow_steps: FlowSteps = .{
        .run_step = b.step("run", "Run the app"),
        .check_step = b.step("check", "Check the app"),
        .test_step = b.step("test", "Run unit tests"),
        .lint_step = b.step("lint", "Run lints"),
    };

    const bench_step = b.step("bench", "Run micro benchmarks");
    add_bench(b, bench_step);

    const version_file = gen_version_file(b, "version", "version", &.{});

    const release = switch (b.graph.release_mode) {
        .off => false,
        .any => blk: {
            b.graph.release_mode = .fast;
            break :blk true;
        },
        else => true,
    };

    return (if (release) &build_release else &build_development)(
        b,
        flow_steps,
        flow_options,
        version_file,
    );
}

const FlowSteps = struct {
    run_step: *std.Build.Step,
    check_step: *std.Build.Step,
    test_step: *std.Build.Step,
    lint_step: *std.Build.Step,
};

const FlowOptions = struct {
    tracy_enabled: bool,
    use_tree_sitter: bool,
    strip: bool,
    use_llvm: ?bool,
    pie: ?bool,
    renderer: Renderer,
    all_targets: bool,
    test_filters: []const []const u8,
    embed_emoji: bool,
    install_tests: bool,
};

fn build_development(
    b: *std.Build,
    flow_steps: FlowSteps,
    flow_options: FlowOptions,
    version_file: std.Build.LazyPath,
) void {
    // The gui renderer links system GL/X11 libraries which are not available
    // via the musl sysroot, so use the native ABI when building it.
    const force_musl = builtin.os.tag == .linux and !flow_options.tracy_enabled and flow_options.renderer != .gui;
    const target = b.resolveTargetQuery(with_default_macos_min(
        b.standardTargetOptionsQueryOnly(.{ .default_target = .{ .abi = if (force_musl) .musl else null } }),
    ));
    const optimize = b.standardOptimizeOption(.{});

    return build_exe(
        b,
        flow_steps,
        flow_options,
        target,
        optimize,
        .{},
        version_file,
    );
}

fn build_release(
    b: *std.Build,
    flow_steps: FlowSteps,
    flow_options: FlowOptions,
    version_file: std.Build.LazyPath,
) void {
    const targets: []const struct { std.Target.Query, Renderer } = if (flow_options.all_targets) &.{
        .{ .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }, .terminal },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu }, .gui },
        .{ .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl }, .terminal },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl }, .terminal },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu }, .gui },
        .{ .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .musleabihf }, .terminal },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .macos }, .terminal },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .macos }, .gui },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .macos }, .terminal },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .macos }, .gui },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .windows }, .terminal },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .windows }, .gui },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .windows }, .terminal },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .windows }, .gui },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .freebsd }, .terminal },
        .{ .{ .cpu_arch = .x86_64, .os_tag = .freebsd }, .gui },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .freebsd }, .terminal },
        .{ .{ .cpu_arch = .aarch64, .os_tag = .freebsd }, .gui },
    } else blk: {
        const maybe_triple = b.option(
            []const u8,
            "target",
            "The CPU architecture, OS, and ABI to build for",
        );
        const triple = maybe_triple orelse {
            const native_target = b.resolveTargetQuery(.{}).result;
            break :blk switch (native_target.os.tag) {
                .linux => &.{
                    .{ .{ .cpu_arch = native_target.cpu.arch, .os_tag = native_target.os.tag, .abi = .musl }, .terminal },
                    .{ .{ .cpu_arch = native_target.cpu.arch, .os_tag = native_target.os.tag, .abi = null }, .gui },
                },
                .windows, .macos, .freebsd => &.{
                    .{ .{ .cpu_arch = native_target.cpu.arch, .os_tag = native_target.os.tag }, .terminal },
                    .{ .{ .cpu_arch = native_target.cpu.arch, .os_tag = native_target.os.tag }, .gui },
                },
                else => &.{
                    .{ .{ .cpu_arch = native_target.cpu.arch, .os_tag = native_target.os.tag }, .terminal },
                },
            };
        };
        const selected_target = std.Build.parseTargetQuery(.{
            .arch_os_abi = triple,
        }) catch |err| switch (err) {
            error.ParseFailed => @panic("unknown target"),
        };
        break :blk switch (selected_target.os_tag.?) {
            .linux => &.{
                .{ .{ .cpu_arch = selected_target.cpu_arch, .os_tag = selected_target.os_tag, .abi = .musl }, .terminal },
                .{ .{ .cpu_arch = selected_target.cpu_arch, .os_tag = selected_target.os_tag, .abi = .gnu }, .gui },
            },
            .windows, .macos, .freebsd => &.{
                .{ .{ .cpu_arch = selected_target.cpu_arch, .os_tag = selected_target.os_tag, .abi = selected_target.abi }, .terminal },
                .{ .{ .cpu_arch = selected_target.cpu_arch, .os_tag = selected_target.os_tag, .abi = selected_target.abi }, .gui },
            },
            else => &.{
                .{ .{ .cpu_arch = selected_target.cpu_arch, .os_tag = selected_target.os_tag, .abi = selected_target.abi }, .terminal },
            },
        };
    };
    const optimize = b.standardOptimizeOption(.{});

    b.getInstallStep().dependOn(&b.addInstallFile(version_file, "version").step);

    for (targets) |t| {
        var options = flow_options;
        options.renderer = t.@"1";
        options.strip = false;
        const target = b.resolveTargetQuery(with_default_macos_min(t.@"0"));
        var triple = std.mem.splitScalar(u8, t.@"0".zigTriple(b.allocator) catch unreachable, '-');
        const arch = triple.next() orelse unreachable;
        const os = triple.next() orelse unreachable;
        const target_path = std.mem.join(b.allocator, "-", &[_][]const u8{ os, arch }) catch unreachable;

        build_exe(
            b,
            flow_steps,
            options,
            target,
            optimize,
            .{ .dest_dir = .{ .override = .{ .custom = target_path } } },
            version_file,
        );
    }
}

/// should match LSMinimumSystemVersion in plist
const macos_version_min: std.SemanticVersion = .{ .major = 13, .minor = 0, .patch = 0 };

fn with_default_macos_min(query: std.Target.Query) std.Target.Query {
    var q = query;
    if (q.os_tag == .macos and q.os_version_min == null)
        q.os_version_min = .{ .semver = macos_version_min };
    return q;
}

pub fn build_exe(
    b: *std.Build,
    flow_steps: FlowSteps,
    flow_options: FlowOptions,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    exe_install_options: std.Build.Step.InstallArtifact.Options,
    version_file: std.Build.LazyPath,
) void {
    const run_step = flow_steps.run_step;
    const check_step = flow_steps.check_step;
    const test_step = flow_steps.test_step;
    const lint_step = flow_steps.lint_step;

    const tracy_enabled = flow_options.tracy_enabled;
    const use_tree_sitter = flow_options.use_tree_sitter;
    const strip = flow_options.strip;
    const use_llvm = flow_options.use_llvm;
    const pie = flow_options.pie;
    const renderer = flow_options.renderer;
    const test_filters = flow_options.test_filters;
    const embed_emoji = flow_options.embed_emoji;
    const install_tests = flow_options.install_tests;

    const use_lld = if (isDarwin(target)) null else use_llvm;
    const is_native = target.query.isNative();
    const options = b.addOptions();
    options.addOption(bool, "enable_tracy", tracy_enabled);
    options.addOption(bool, "use_tree_sitter", use_tree_sitter);
    options.addOption(bool, "gui", renderer == .gui);

    const options_mod = options.createModule();

    std.Io.Dir.cwd().createDir(b.graph.io, ".cache", .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => std.debug.panic("makeDir(\".cache\") failed: {any}", .{e}),
    };
    std.Io.Dir.cwd().createDir(b.graph.io, ".cache/cdb", .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => std.debug.panic("makeDir(\".cache/cdb\") failed: {any}", .{e}),
    };

    const version_info_file = gen_version_file(b, "info", "version_info", &.{
        target.result.zigTriple(b.allocator) catch @panic("OOM"),
        @tagName(renderer),
        @tagName(optimize),
        builtin.zig_version_string,
        @tagName(builtin.zig_backend),
    });

    const vaxis_dep = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_mod = vaxis_dep.module("vaxis");

    const flags_dep = b.dependency("flags", .{
        .target = target,
        .optimize = optimize,
    });

    const dizzy_dep = b.dependency("dizzy", .{
        .target = target,
        .optimize = optimize,
    });

    const fuzzig_dep = b.dependency("fuzzig", .{
        .target = target,
        .optimize = optimize,
    });

    const thespian_dep = b.dependency("thespian", .{
        .target = target,
        .optimize = optimize_deps,
        .enable_tracy = tracy_enabled,
    });

    const thespian_mod = thespian_dep.module("thespian");

    const cbor_dep = thespian_dep.builder.dependency("cbor", .{
        .target = target,
        .optimize = optimize_deps,
    });
    const cbor_mod = cbor_dep.module("cbor");
    const remote_mod = thespian_dep.module("remote");

    const tracy_dep = if (tracy_enabled) thespian_dep.builder.dependency("zig_tracy", .{
        .target = target,
        .optimize = optimize,
    }) else undefined;
    const tracy_mod = if (tracy_enabled) tracy_dep.module("tracy") else b.createModule(.{
        .root_source_file = b.path("src/tracy_noop.zig"),
    });

    const zeit_dep = b.dependency("zeit", .{
        .target = target,
        .optimize = optimize,
    });
    const zeit_mod = zeit_dep.module("zeit");

    const regex_dep = b.dependency("regex", .{
        .target = target,
        .optimize = optimize,
    });
    const regex_mod = regex_dep.module("regex");

    const themes_dep = b.dependency("themes", .{});
    const vscode_theme_mod = b.createModule(.{
        .root_source_file = themes_dep.path("src/vscode_theme.zig"),
        .imports = &.{
            .{ .name = "theme", .module = themes_dep.module("theme") },
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const syntax_dep = b.dependency("syntax", .{
        .target = target,
        .optimize = optimize_deps,
        .use_tree_sitter = use_tree_sitter,
        .@"use-llvm" = use_llvm,
    });
    const syntax_mod = syntax_dep.module("syntax");

    const nightwatch_dep = if (target.result.os.tag == .macos) b.dependency("nightwatch", .{
        .target = target,
        .optimize = optimize,
        .macos_fsevents = true,
    }) else b.dependency("nightwatch", .{
        .target = target,
        .optimize = optimize,
    });
    const nightwatch_mod = nightwatch_dep.module("nightwatch");

    const Translator = @import("translate_c").Translator;
    const translate_c = b.dependency("translate_c", .{});

    const help_mod = b.createModule(.{
        .root_source_file = b.path("help.md"),
    });

    const soft_root_mod = b.createModule(.{
        .root_source_file = b.path("src/soft_root.zig"),
        .imports = &.{},
    });

    const crash_mod = b.createModule(.{
        .root_source_file = b.path("src/crash.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "build_options", .module = options_mod },
        },
    });

    const time_fmt_mod = b.createModule(.{
        .root_source_file = b.path("src/time_fmt.zig"),
    });

    const vars_mod = b.createModule(.{
        .root_source_file = b.path("src/vars.zig"),
    });

    const config_mod = b.createModule(.{
        .root_source_file = b.path("src/config.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "build_options", .module = options_mod },
        },
    });

    const gui_config_mod = b.createModule(.{
        .root_source_file = b.path("src/gui_config.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const file_link_mod = b.createModule(.{
        .root_source_file = b.path("src/file_link.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "thespian", .module = thespian_mod },
        },
    });

    const file_type_config_mod = b.createModule(.{
        .root_source_file = b.path("src/file_type_config.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "syntax", .module = syntax_mod },
        },
    });

    const argv_mod = b.createModule(.{
        .root_source_file = b.path("src/argv.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const lsp_config_mod = b.createModule(.{
        .root_source_file = b.path("src/lsp_config.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const log_mod = b.createModule(.{
        .root_source_file = b.path("src/log.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
        },
    });

    const SessionContext_mod = b.createModule(.{
        .root_source_file = b.path("src/SessionContext.zig"),
    });

    const command_mod = b.createModule(.{
        .root_source_file = b.path("src/command.zig"),
        .imports = &.{
            .{ .name = "SessionContext", .module = SessionContext_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const EventHandler_mod = b.createModule(.{
        .root_source_file = b.path("src/EventHandler.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
        },
    });

    const VcsStatus_mod = b.createModule(.{
        .root_source_file = b.path("src/VcsStatus.zig"),
        .imports = &.{},
    });

    const VcsBlame_mod = b.createModule(.{
        .root_source_file = b.path("src/VcsBlame.zig"),
        .imports = &.{},
    });

    const color_mod = b.createModule(.{
        .root_source_file = b.path("src/color.zig"),
    });

    const xterm_mod = b.createModule(.{
        .root_source_file = b.path("src/xterm.zig"),
    });

    const match_mod = b.createModule(.{
        .root_source_file = b.path("src/match.zig"),
    });

    const gitignore_mod = b.createModule(.{
        .root_source_file = b.path("src/gitignore/gitignore.zig"),
    });

    const dbus_mod = b.createModule(.{
        .root_source_file = b.path("src/dbus/dbus.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
        },
    });

    const rc_common_mod = b.createModule(.{
        .root_source_file = b.path("src/rc/common/common.zig"),
        .imports = &.{
            .{ .name = "version", .module = b.createModule(.{ .root_source_file = version_file }) },
        },
    });

    const RcServer_mod = b.createModule(.{
        .root_source_file = b.path("src/rc/server/RcServer.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "remote", .module = remote_mod },
            .{ .name = "common", .module = rc_common_mod },
        },
    });

    const Slave_mod = b.createModule(.{
        .root_source_file = b.path("src/rc/slave/Slave.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "remote", .module = remote_mod },
            .{ .name = "common", .module = rc_common_mod },
        },
    });

    const RcClient_mod = b.createModule(.{
        .root_source_file = b.path("src/rc/client/RcClient.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "remote", .module = remote_mod },
            .{ .name = "common", .module = rc_common_mod },
        },
    });
    if (b.lazyDependency("flow_sprite", .{ .target = target, .optimize = optimize_deps })) |flow_sprite_dep|
        RcClient_mod.addImport("z2d", flow_sprite_dep.builder.dependency("z2d", .{
            .target = target,
            .optimize = optimize_deps,
        }).module("z2d"));

    const syntax_validator_mod = b.createModule(.{
        .root_source_file = b.path("src/syntax_validator.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "syntax", .module = syntax_mod },
            .{ .name = "match", .module = match_mod },
            .{ .name = "regex", .module = regex_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const bin_path_mod = b.createModule(.{
        .root_source_file = b.path("src/bin_path.zig"),
    });

    const snippet_mod = b.createModule(.{
        .root_source_file = b.path("src/snippet.zig"),
    });

    const TypedInt_mod = b.createModule(.{
        .root_source_file = b.path("src/TypedInt.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const cbor_sso_mod = b.createModule(.{
        .root_source_file = b.path("src/cbor_sso.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const file_watcher_mod = b.createModule(.{
        .root_source_file = b.path("src/file_watcher.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "nightwatch", .module = nightwatch_mod },
            .{ .name = "gitignore", .module = gitignore_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
        },
    });

    const EditSet_mod = b.createModule(.{
        .root_source_file = b.path("src/EditSet.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "dizzy", .module = dizzy_dep.module("dizzy") },
        },
    });

    const lsp_types_mod = b.createModule(.{
        .root_source_file = b.path("src/lsp_types.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "EditSet", .module = EditSet_mod },
        },
    });

    const FileStore_mod = b.createModule(.{
        .root_source_file = b.path("src/FileStore.zig"),
        .imports = &.{
            .{ .name = "EditSet", .module = EditSet_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "file_watcher", .module = file_watcher_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const EditorConfig_mod = b.createModule(.{
        .root_source_file = b.path("src/EditorConfig.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const Buffer_mod = b.createModule(.{
        .root_source_file = b.path("src/buffer/Buffer.zig"),
        .imports = &.{
            .{ .name = "EditSet", .module = EditSet_mod },
            .{ .name = "FileStore", .module = FileStore_mod },
            .{ .name = "tracy", .module = tracy_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "cbor_sso", .module = cbor_sso_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "TypedInt", .module = TypedInt_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
            .{ .name = "file_type_config", .module = file_type_config_mod },
            .{ .name = "VcsBlame", .module = VcsBlame_mod },
            .{ .name = "regex", .module = regex_mod },
            .{ .name = "config", .module = config_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "EventHandler", .module = EventHandler_mod },
        },
    });

    const fetch_mod = b.createModule(.{
        .root_source_file = b.path("src/fetch.zig"),
    });

    const double_mapped_ring_buffer_mod = b.createModule(.{
        .root_source_file = b.path("src/DoubleMappedRingBuffer.zig"),
    });

    const command_line_mod = b.createModule(.{
        .root_source_file = b.path("src/command_line.zig"),
    });

    const Terminal_mod = b.createModule(.{
        .root_source_file = b.path("src/terminal/Terminal.zig"),
        .imports = &.{
            .{ .name = "config", .module = config_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
            .{ .name = "DoubleMappedRingBuffer", .module = double_mapped_ring_buffer_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "xterm", .module = xterm_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "command_line", .module = command_line_mod },
        },
    });

    const input_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/vaxis/input.zig"),
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });

    const MouseEvent_mod = b.createModule(.{
        .root_source_file = b.path("src/MouseEvent.zig"),
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "config", .module = config_mod },
        },
    });

    const tui_renderer_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/vaxis/renderer.zig"),
        .imports = &.{
            .{ .name = "SessionContext", .module = SessionContext_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
            .{ .name = "input", .module = input_mod },
            .{ .name = "MouseEvent", .module = MouseEvent_mod },
            .{ .name = "theme", .module = themes_dep.module("theme") },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "Buffer", .module = Buffer_mod },
            .{ .name = "color", .module = color_mod },
            .{ .name = "TypedInt", .module = TypedInt_mod },
            .{ .name = "crash", .module = crash_mod },
        },
    });

    const headless_renderer_imports: []const std.Build.Module.Import = &.{
        .{ .name = "vaxis", .module = vaxis_mod },
        .{ .name = "MouseEvent", .module = MouseEvent_mod },
        .{ .name = "theme", .module = themes_dep.module("theme") },
        .{ .name = "cbor", .module = cbor_mod },
        .{ .name = "thespian", .module = thespian_mod },
        .{ .name = "color", .module = color_mod },
        .{ .name = "soft_root", .module = soft_root_mod },
        .{ .name = "tuirenderer", .module = tui_renderer_mod },
    };

    const headless_renderer_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/headless/renderer.zig"),
        .imports = headless_renderer_imports,
    });

    const renderer_mod = blk: {
        switch (renderer) {
            .terminal => break :blk tui_renderer_mod,
            .headless => break :blk headless_renderer_mod,
            .gui => {
                const wio_dep_lazy = b.lazyDependency("wio", .{
                    .target = target,
                    .optimize = optimize_deps,
                    .enable_opengl = true,
                });
                const sokol_dep_lazy = b.lazyDependency("sokol", .{
                    .target = target,
                    .optimize = optimize_deps,
                    .gl = switch (target.result.os.tag) {
                        .windows => false,
                        else => true,
                    },
                    .dont_link_system_libs = true,
                    .libs = "log,gfx",
                });

                const wio_dep = wio_dep_lazy orelse break :blk tui_renderer_mod;
                const sokol_dep = sokol_dep_lazy orelse break :blk tui_renderer_mod;

                const wio_mod = wio_dep.module("wio");
                const sokol_mod = sokol_dep.module("sokol");

                const cross_unix = switch (target.result.os.tag) {
                    .linux, .freebsd => !is_native,
                    else => false,
                };
                const flow_gui_headers_dep = if (cross_unix)
                    b.lazyDependency("flow_gui_headers", .{}) orelse break :blk tui_renderer_mod
                else
                    null;
                if (cross_unix) {
                    const sokol_clib = sokol_dep.artifact("sokol_clib");
                    if (b.lazyDependency("wio_unix_headers", .{})) |unix_headers|
                        sokol_clib.root_module.addSystemIncludePath(unix_headers.path("."));
                    sokol_clib.root_module.addSystemIncludePath(flow_gui_headers_dep.?.path("include"));
                } else if (target.result.os.tag == .freebsd) {
                    sokol_dep.artifact("sokol_clib").root_module.linkSystemLibrary("gl", .{});
                }

                const cross_macos = target.result.os.tag == .macos and !is_native;
                if (cross_macos) {
                    const sokol_clib = sokol_dep.artifact("sokol_clib");
                    if (wio_dep.builder.lazyDependency("wio_macos_sdk", .{})) |macos_sdk| {
                        sokol_clib.root_module.addSystemFrameworkPath(macos_sdk.path("System/Library/Frameworks"));
                        sokol_clib.root_module.addSystemIncludePath(macos_sdk.path("usr/include"));
                        sokol_clib.root_module.addLibraryPath(macos_sdk.path("usr/lib"));
                    }
                }

                const sokol_build = b.lazyImport(@This(), "sokol") orelse break :blk tui_renderer_mod;
                const shader_lang: ShaderLang = switch (target.result.os.tag) {
                    .windows => .hlsl5,
                    else => .glsl410,
                };
                const shader_source = b.fmt("src/gui/gpu/builtin.{t}.zig", .{shader_lang});
                const shader_path = if (sokol_build.host_has_shdc) shader: {
                    const shdc = sokol_build.shdc;
                    const slang: shdc.Slang = switch (shader_lang) {
                        .glsl410 => .{ .glsl410 = true },
                        .hlsl5 => .{ .hlsl5 = true },
                    };
                    const generated = shdc.compile(b, .{
                        .shdc_dep = sokol_dep.builder.dependency("shdc", .{}),
                        .input = "src/gui/gpu/builtin.glsl",
                        .output = "builtin.glsl.zig",
                        .slang = slang,
                        .format = .sokol_zig,
                    }) catch |e| std.debug.panic("sokol-shdc compile failed: {s}", .{@errorName(e)});
                    const crlf2lf = crlf2lf_tool orelse tool: {
                        const tool = b.addExecutable(.{
                            .name = "crlf2lf",
                            .root_module = b.createModule(.{
                                .root_source_file = b.path("src/crlf2lf.zig"),
                                .target = b.graph.host,
                                .optimize = .debug,
                            }),
                        });
                        crlf2lf_tool = tool;
                        break :tool tool;
                    };
                    const normalize = b.addRunArtifact(crlf2lf);
                    normalize.addFileArg(generated);
                    const normalized = normalize.addOutputFileArg(b.fmt("builtin.{t}.zig", .{shader_lang}));
                    if (!shader_sources_updated.contains(shader_lang)) {
                        shader_sources_updated.insert(shader_lang);
                        const update = b.addUpdateSourceFiles();
                        update.addCopyFileToSource(normalized, shader_source);
                        b.getInstallStep().dependOn(&update.step);
                        lint_fmt(b, lint_step).dependOn(&update.step);
                    }
                    break :shader normalized;
                } else b.path(shader_source);
                const shader_mod = b.createModule(.{
                    .root_source_file = shader_path,
                    .imports = &.{.{ .name = "sokol", .module = sokol_mod }},
                });

                const gui_xy_mod = b.createModule(.{ .root_source_file = b.path("src/gui/xy.zig") });
                const gui_blit_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/rasterizer/blit.zig"),
                    .target = target,
                    .optimize = .fast,
                });
                const gui_glyph_constraint_mod = b.createModule(.{ .root_source_file = b.path("src/gui/glyph_constraint.zig") });
                const gui_face_metrics_mod = b.createModule(.{ .root_source_file = b.path("src/gui/rasterizer/face_metrics.zig") });
                const gui_loaded_faces_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/rasterizer/loaded_faces.zig"),
                    .imports = &.{.{ .name = "soft_root", .module = soft_root_mod }},
                });
                const gui_cell_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/cell.zig"),
                    .imports = &.{
                        .{ .name = "color", .module = color_mod },
                    },
                });
                const gui_glyph_atlas_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/GlyphAtlas.zig"),
                    .imports = &.{
                        .{ .name = "xy", .module = gui_xy_mod },
                    },
                });
                const flow_sprite_dep = b.lazyDependency("flow_sprite", .{
                    .target = target,
                    .optimize = optimize_deps,
                }) orelse break :blk tui_renderer_mod;
                const flow_sprite_mod = flow_sprite_dep.module("sprite");
                const z2d_mod = flow_sprite_dep.builder.dependency("z2d", .{
                    .target = target,
                    .optimize = optimize_deps,
                }).module("z2d");

                const uucode_utils_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/uucode_utils.zig"),
                    .target = target,
                    .imports = &.{
                        .{ .name = "vaxis", .module = vaxis_mod },
                    },
                });

                const combined_rasterizer_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/rasterizer/combined.zig"),
                    .target = target,
                    .imports = &.{
                        .{ .name = "xy", .module = gui_xy_mod },
                        .{ .name = "gui_config", .module = gui_config_mod },
                        .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                    },
                });

                const nerd_font_mod = blk2: {
                    const nerd_dep = b.lazyDependency("nerd_fonts", .{}) orelse break :blk2 null;
                    break :blk2 b.createModule(.{
                        .root_source_file = nerd_dep.path("SymbolsNerdFontMono-Regular.ttf"),
                    });
                };

                const noto_emoji_font_mod = blk2: {
                    const flow_fonts_dep = b.lazyDependency("flow_fonts", .{}) orelse break :blk2 null;
                    break :blk2 b.createModule(.{
                        .root_source_file = flow_fonts_dep.path("noto-emoji-2.051/NotoColorEmoji.ttf"),
                    });
                };

                const Face = struct { name: []const u8, file: []const u8 };
                const iosevka_faces = [_]Face{
                    .{ .name = "iosevka_light", .file = "iosevka-34.8.0/Iosevka-Light.ttf" },
                    .{ .name = "iosevka_medium", .file = "iosevka-34.8.0/Iosevka-Medium.ttf" },
                    .{ .name = "iosevka_extrabold", .file = "iosevka-34.8.0/Iosevka-ExtraBold.ttf" },
                    .{ .name = "iosevka_light_italic", .file = "iosevka-34.8.0/Iosevka-LightItalic.ttf" },
                    .{ .name = "iosevka_medium_italic", .file = "iosevka-34.8.0/Iosevka-MediumItalic.ttf" },
                    .{ .name = "iosevka_extrabold_italic", .file = "iosevka-34.8.0/Iosevka-ExtraBoldItalic.ttf" },
                };
                const iosevka_mods: ?[iosevka_faces.len]*std.Build.Module = blk2: {
                    const flow_fonts_dep = b.lazyDependency("flow_fonts", .{}) orelse break :blk2 null;
                    var mods: [iosevka_faces.len]*std.Build.Module = undefined;
                    inline for (iosevka_faces, 0..) |face, i| {
                        mods[i] = b.createModule(.{
                            .root_source_file = flow_fonts_dep.path(face.file),
                        });
                    }
                    break :blk2 mods;
                };

                const add_iosevka = struct {
                    fn f(mod: *std.Build.Module, mods: ?[iosevka_faces.len]*std.Build.Module) void {
                        const m = mods orelse return;
                        inline for (iosevka_faces, 0..) |face, i|
                            mod.addImport(face.name, m[i]);
                    }
                }.f;

                const gui_embed_options = b.addOptions();
                gui_embed_options.addOption(bool, "embed_emoji", embed_emoji);
                const gui_embed_options_mod = gui_embed_options.createModule();

                if (target.result.os.tag == .windows) {
                    const win32_dep = b.lazyDependency("win32", .{}) orelse break :blk tui_renderer_mod;
                    const win32_mod = win32_dep.module("win32");
                    const dwrite_rasterizer_mod = b.createModule(.{
                        .root_source_file = b.path("src/gui/rasterizer/dwrite.zig"),
                        .target = target,
                        .imports = &.{
                            .{ .name = "xy", .module = gui_xy_mod },
                            .{ .name = "gui_config", .module = gui_config_mod },
                            .{ .name = "win32", .module = win32_mod },
                            .{ .name = "uucode_utils", .module = uucode_utils_mod },
                            .{ .name = "flow_sprite", .module = flow_sprite_mod },
                            .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                            .{ .name = "face_metrics", .module = gui_face_metrics_mod },
                            .{ .name = "loaded_faces", .module = gui_loaded_faces_mod },
                            .{ .name = "blit", .module = gui_blit_mod },
                            .{ .name = "build_options", .module = gui_embed_options_mod },
                        },
                    });
                    if (nerd_font_mod) |m| dwrite_rasterizer_mod.addImport("nerd_font", m);
                    if (noto_emoji_font_mod) |m| dwrite_rasterizer_mod.addImport("noto_emoji_font", m);
                    add_iosevka(dwrite_rasterizer_mod, iosevka_mods);
                    combined_rasterizer_mod.addImport("dw_rasterizer", dwrite_rasterizer_mod);
                } else {
                    const have_freetype = target.result.os.tag != .macos;
                    const have_coretext = target.result.os.tag == .macos;

                    if (have_coretext) {
                        const coretext_rasterizer_mod = b.createModule(.{
                            .root_source_file = b.path("src/gui/rasterizer/coretext.zig"),
                            .target = target,
                            .imports = &.{
                                .{ .name = "xy", .module = gui_xy_mod },
                                .{ .name = "gui_config", .module = gui_config_mod },
                                .{ .name = "uucode_utils", .module = uucode_utils_mod },
                                .{ .name = "flow_sprite", .module = flow_sprite_mod },
                                .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                                .{ .name = "face_metrics", .module = gui_face_metrics_mod },
                                .{ .name = "loaded_faces", .module = gui_loaded_faces_mod },
                                .{ .name = "blit", .module = gui_blit_mod },
                                .{ .name = "build_options", .module = gui_embed_options_mod },
                            },
                        });
                        if (nerd_font_mod) |m| coretext_rasterizer_mod.addImport("nerd_font", m);
                        if (noto_emoji_font_mod) |m| coretext_rasterizer_mod.addImport("noto_emoji_font", m);
                        add_iosevka(coretext_rasterizer_mod, iosevka_mods);
                        if (cross_macos) {
                            if (wio_dep.builder.lazyDependency("wio_macos_sdk", .{})) |macos_sdk|
                                coretext_rasterizer_mod.addSystemFrameworkPath(macos_sdk.path("System/Library/Frameworks"));
                        }
                        coretext_rasterizer_mod.linkFramework("CoreFoundation", .{});
                        coretext_rasterizer_mod.linkFramework("CoreGraphics", .{});
                        coretext_rasterizer_mod.linkFramework("CoreText", .{});
                        coretext_rasterizer_mod.link_libc = true;
                        combined_rasterizer_mod.addImport("ct_rasterizer", coretext_rasterizer_mod);
                    }

                    const tt_dep = b.lazyDependency("TrueType", .{
                        .target = target,
                        .optimize = optimize_deps,
                    }) orelse break :blk tui_renderer_mod;

                    const font_finder_mod = b.createModule(.{
                        .root_source_file = b.path("src/gui/rasterizer/font_finder.zig"),
                        .target = target,
                    });
                    if (target.result.os.tag == .linux or target.result.os.tag == .freebsd) {
                        const fontconfig_c_step: Translator = .init(translate_c, .{
                            .c_source_file = b.path("src/gui/rasterizer/font_finder/fontconfig_c.h"),
                            .target = target,
                            .optimize = optimize,
                        });
                        if (is_native) {
                            font_finder_mod.linkSystemLibrary("fontconfig", .{});
                        } else {
                            const fv = b.lazyImport(@This(), "flow_gui_headers") orelse break :blk tui_renderer_mod;
                            font_finder_mod.addObjectFile(fv.stubSharedLib(b, target, optimize, "fontconfig", 1, &fv.fontconfig_stub_symbols).getEmittedBin());
                            font_finder_mod.addIncludePath(flow_gui_headers_dep.?.path("include"));
                            fontconfig_c_step.addIncludePath(flow_gui_headers_dep.?.path("include"));
                        }
                        font_finder_mod.link_libc = true;
                        font_finder_mod.addImport("c", fontconfig_c_step.mod);
                    }

                    const fallback_resolver_mod = b.createModule(.{
                        .root_source_file = b.path("src/gui/rasterizer/fallback_resolver.zig"),
                        .target = target,
                        .imports = &.{
                            .{ .name = "font_finder", .module = font_finder_mod },
                            .{ .name = "face_metrics", .module = gui_face_metrics_mod },
                            .{ .name = "loaded_faces", .module = gui_loaded_faces_mod },
                        },
                    });

                    const truetype_rasterizer_mod = b.createModule(.{
                        .root_source_file = b.path("src/gui/rasterizer/truetype.zig"),
                        .target = target,
                        .imports = &.{
                            .{ .name = "soft_root", .module = soft_root_mod },
                            .{ .name = "TrueType", .module = tt_dep.module("TrueType") },
                            .{ .name = "xy", .module = gui_xy_mod },
                            .{ .name = "flow_sprite", .module = flow_sprite_mod },
                            .{ .name = "font_finder", .module = font_finder_mod },
                            .{ .name = "fallback_resolver", .module = fallback_resolver_mod },
                            .{ .name = "gui_config", .module = gui_config_mod },
                            .{ .name = "uucode_utils", .module = uucode_utils_mod },
                            .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                            .{ .name = "blit", .module = gui_blit_mod },
                        },
                    });
                    if (nerd_font_mod) |m| truetype_rasterizer_mod.addImport("nerd_font", m);
                    add_iosevka(truetype_rasterizer_mod, iosevka_mods);

                    if (have_freetype) {
                        const freetype_rasterizer_mod = b.createModule(.{
                            .root_source_file = b.path("src/gui/rasterizer/freetype.zig"),
                            .target = target,
                            .imports = &.{
                                .{ .name = "xy", .module = gui_xy_mod },
                                .{ .name = "flow_sprite", .module = flow_sprite_mod },
                                .{ .name = "font_finder", .module = font_finder_mod },
                                .{ .name = "fallback_resolver", .module = fallback_resolver_mod },
                                .{ .name = "gui_config", .module = gui_config_mod },
                                .{ .name = "uucode_utils", .module = uucode_utils_mod },
                                .{ .name = "build_options", .module = gui_embed_options_mod },
                                .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                                .{ .name = "blit", .module = gui_blit_mod },
                            },
                        });
                        if (nerd_font_mod) |m| freetype_rasterizer_mod.addImport("nerd_font", m);
                        if (noto_emoji_font_mod) |m| freetype_rasterizer_mod.addImport("noto_emoji_font", m);
                        add_iosevka(freetype_rasterizer_mod, iosevka_mods);
                        if (cross_unix) {
                            const fv = b.lazyImport(@This(), "flow_gui_headers") orelse break :blk tui_renderer_mod;
                            freetype_rasterizer_mod.addObjectFile(fv.stubSharedLib(b, target, optimize, "freetype", 6, &fv.freetype_stub_symbols).getEmittedBin());
                        } else {
                            freetype_rasterizer_mod.linkSystemLibrary("freetype2", .{});
                        }
                        const freetype_dep = b.lazyDependency("freetype", .{}) orelse break :blk tui_renderer_mod;
                        freetype_rasterizer_mod.addIncludePath(freetype_dep.path("include"));
                        freetype_rasterizer_mod.link_libc = true;

                        const freetype_c_step: Translator = .init(translate_c, .{
                            .c_source_file = b.path("src/gui/rasterizer/freetype_c.h"),
                            .target = target,
                            .optimize = optimize,
                        });
                        freetype_c_step.addIncludePath(freetype_dep.path("include"));
                        freetype_rasterizer_mod.addImport("c", freetype_c_step.mod);

                        combined_rasterizer_mod.addImport("ft_rasterizer", freetype_rasterizer_mod);
                    }

                    combined_rasterizer_mod.addImport("tt_rasterizer", truetype_rasterizer_mod);
                }

                const gpu_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/gpu/gpu.zig"),
                    .imports = &.{
                        .{ .name = "color", .module = color_mod },
                        .{ .name = "sokol", .module = sokol_mod },
                        .{ .name = "rasterizer", .module = combined_rasterizer_mod },
                        .{ .name = "xy", .module = gui_xy_mod },
                        .{ .name = "cell", .module = gui_cell_mod },
                        .{ .name = "GlyphAtlas", .module = gui_glyph_atlas_mod },
                        .{ .name = "shader", .module = shader_mod },
                    },
                });
                if (target.result.os.tag == .windows) {
                    const win32_dep = b.lazyDependency("win32", .{}) orelse break :blk tui_renderer_mod;
                    gpu_mod.addImport("win32", win32_dep.module("win32"));
                }

                const nerd_font_attributes_mod = b.createModule(.{
                    .root_source_file = flow_sprite_dep.path("src/font/nerd_font_attributes.zig"),
                    .imports = &.{
                        .{ .name = "Glyph.zig", .module = b.createModule(.{
                            .root_source_file = b.path("src/gui/GlyphAdaptor.zig"),
                            .imports = &.{
                                .{ .name = "glyph_constraint", .module = gui_glyph_constraint_mod },
                            },
                        }) },
                    },
                });

                const app_mod = b.createModule(.{
                    .root_source_file = b.path("src/gui/wio/app.zig"),
                    .imports = &.{
                        .{ .name = "color", .module = color_mod },
                        .{ .name = "wio", .module = wio_mod },
                        .{ .name = "sokol", .module = sokol_mod },
                        .{ .name = "gpu", .module = gpu_mod },
                        .{ .name = "thespian", .module = thespian_mod },
                        .{ .name = "cbor", .module = cbor_mod },
                        .{ .name = "vaxis", .module = vaxis_mod },
                        .{ .name = "MouseEvent", .module = MouseEvent_mod },
                        .{ .name = "uucode_utils", .module = uucode_utils_mod },
                        .{ .name = "nerd_font_attributes", .module = nerd_font_attributes_mod },
                        .{ .name = "xterm", .module = xterm_mod },
                        .{ .name = "soft_root", .module = soft_root_mod },
                        .{ .name = "gui_config", .module = gui_config_mod },
                        .{ .name = "tuirenderer", .module = tui_renderer_mod },
                        .{ .name = "z2d", .module = z2d_mod },
                    },
                });

                if (target.result.os.tag == .windows) {
                    const win32_dep = b.lazyDependency("win32", .{}) orelse break :blk tui_renderer_mod;
                    const win32_mod = win32_dep.module("win32");
                    const d3d11_swapchain_mod = b.createModule(.{
                        .root_source_file = b.path("src/gui/wio/d3d11_swapchain.zig"),
                        .target = target,
                        .imports = &.{
                            .{ .name = "win32", .module = win32_mod },
                        },
                    });
                    app_mod.addImport("d3d11_swapchain", d3d11_swapchain_mod);
                    app_mod.addImport("win32", win32_mod);
                }

                const mod = b.createModule(.{
                    .root_source_file = b.path("src/renderer/gui/renderer.zig"),
                    .imports = &.{
                        .{ .name = "soft_root", .module = soft_root_mod },
                        .{ .name = "color", .module = color_mod },
                        .{ .name = "theme", .module = themes_dep.module("theme") },
                        .{ .name = "cbor", .module = cbor_mod },
                        .{ .name = "thespian", .module = thespian_mod },
                        .{ .name = "input", .module = input_mod },
                        .{ .name = "MouseEvent", .module = MouseEvent_mod },
                        .{ .name = "app", .module = app_mod },
                        .{ .name = "tuirenderer", .module = tui_renderer_mod },
                        .{ .name = "vaxis", .module = vaxis_mod },
                        .{ .name = "uucode_utils", .module = uucode_utils_mod },
                        .{ .name = "rasterizer", .module = combined_rasterizer_mod },
                    },
                });
                break :blk mod;
            },
        }
    };

    const keybind_mod = b.createModule(.{
        .root_source_file = b.path("src/keybind/keybind.zig"),
        .imports = &.{
            .{ .name = "SessionContext", .module = SessionContext_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "command", .module = command_mod },
            .{ .name = "EventHandler", .module = EventHandler_mod },
            .{ .name = "input", .module = input_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "Buffer", .module = Buffer_mod },
            .{ .name = "config", .module = config_mod },
        },
    });

    const keybind_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-keybind",
            .filters = test_filters,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/keybind/keybind.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("command", command_mod);
        tests.root_module.addImport("EventHandler", EventHandler_mod);
        tests.root_module.addImport("SessionContext", SessionContext_mod);
        tests.root_module.addImport("input", input_mod);
        tests.root_module.addImport("thespian", thespian_mod);
        tests.root_module.addImport("log", log_mod);
        tests.root_module.addImport("Buffer", Buffer_mod);
        tests.root_module.addImport("config", config_mod);
        tests.root_module.addImport("soft_root", soft_root_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const headless_renderer_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-headless_renderer",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/renderer/headless/renderer.zig"),
                .target = target,
                .optimize = optimize,
                .imports = headless_renderer_imports,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const edit_set_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-edit_set",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/EditSet.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("dizzy", dizzy_dep.module("dizzy"));
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const SessionContext_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-SessionContext",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/SessionContext.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const cbor_sso_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-cbor_sso",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/cbor_sso.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const match_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-match",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/match.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const editorconfig_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-editorconfig",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/EditorConfig.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "cbor", .module = cbor_mod },
                    .{ .name = "thespian", .module = thespian_mod },
                    .{ .name = "soft_root", .module = soft_root_mod },
                },
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const gitignore_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-gitignore",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gitignore/gitignore.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const gitignore_differential_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-gitignore-differential",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gitignore/differential_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const dbus_test_run_cmd: ?*std.Build.Step.Run = if (target.result.os.tag == .windows) null else blk: {
        const tests = b.addTest(.{
            .name = "test-dbus",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/dbus/dbus.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("thespian", thespian_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const rc_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-rc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/rc/test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "cbor", .module = cbor_mod },
                    .{ .name = "thespian", .module = thespian_mod },
                    .{ .name = "remote", .module = remote_mod },
                    .{ .name = "common", .module = rc_common_mod },
                    .{ .name = "RcServer", .module = RcServer_mod },
                    .{ .name = "RcClient", .module = RcClient_mod },
                    .{ .name = "Slave", .module = Slave_mod },
                },
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const file_store_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-FileStore",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/FileStore.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "EditSet", .module = EditSet_mod },
                    .{ .name = "cbor", .module = cbor_mod },
                    .{ .name = "thespian", .module = thespian_mod },
                    .{ .name = "log", .module = log_mod },
                    .{ .name = "file_watcher", .module = file_watcher_mod },
                    .{ .name = "soft_root", .module = soft_root_mod },
                },
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const glyph_constraint_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-glyph_constraint",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gui/glyph_constraint.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const glyph_atlas_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-glyph_atlas",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gui/GlyphAtlas.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("xy", b.createModule(.{
            .root_source_file = b.path("src/gui/xy.zig"),
        }));
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const clipboard_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-clipboard",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tui/Clipboard.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_screen_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_screen",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/Screen.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("vaxis", vaxis_mod);
        tests.root_module.addImport("DoubleMappedRingBuffer", double_mapped_ring_buffer_mod);
        tests.root_module.addImport("cbor", cbor_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/Terminal.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "config", .module = config_mod },
                    .{ .name = "vaxis", .module = vaxis_mod },
                    .{ .name = "DoubleMappedRingBuffer", .module = double_mapped_ring_buffer_mod },
                    .{ .name = "cbor", .module = cbor_mod },
                    .{ .name = "xterm", .module = xterm_mod },
                    .{ .name = "soft_root", .module = soft_root_mod },
                    .{ .name = "command_line", .module = command_line_mod },
                },
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_line_store_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_line_store",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/LineStore.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("DoubleMappedRingBuffer", double_mapped_ring_buffer_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_key_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_key",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/key.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("vaxis", vaxis_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_parser_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_parser",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/Parser.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const command_line_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-command_line",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/command_line.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_wt_profiles_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_wt_profiles",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/WtProfiles.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("soft_root", soft_root_mod);
        tests.root_module.addImport("command_line", command_line_mod);
        tests.root_module.addImport("config", config_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const terminal_icons_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-terminal_icons",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/terminal/icons.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const double_mapped_ring_buffer_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-double_mapped_ring_buffer",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/DoubleMappedRingBuffer.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const fetch_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-fetch",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/fetch.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const chord_key_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-chord_key",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gui/wio/chord_key.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const mouse_event_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-mouse_event",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/MouseEvent.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("vaxis", vaxis_mod);
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("config", config_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const syntax_validator_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-syntax_validator",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/syntax_validator.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("syntax", syntax_mod);
        tests.root_module.addImport("match", match_mod);
        tests.root_module.addImport("regex", regex_mod);
        tests.root_module.addImport("soft_root", soft_root_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const richdoc_test_run_cmd = blk: {
        const tests = b.addTest(.{
            .name = "test-richdoc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/richdoc/richdoc.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.addImport("cbor", cbor_mod);
        tests.root_module.addImport("syntax", syntax_mod);
        tests.root_module.addImport("syntax_validator", syntax_validator_mod);
        tests.root_module.addImport("vaxis", vaxis_mod);
        tests.root_module.addImport("build_options", options_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const stdio_capture_test_run_cmd: ?*std.Build.Step.Run = if (target.result.os.tag == .windows) null else blk: {
        const tests = b.addTest(.{
            .name = "test-stdio_capture",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tui/stdio_capture.zig"),
                .target = target,
                .optimize = optimize,
            }),
            .filters = test_filters,
        });
        tests.root_module.link_libc = true;
        tests.root_module.addImport("thespian", thespian_mod);
        if (install_tests) b.installArtifact(tests);
        break :blk b.addRunArtifact(tests);
    };

    const shell_mod = b.createModule(.{
        .root_source_file = b.path("src/shell.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "vars", .module = vars_mod },
            .{ .name = "command_line", .module = command_line_mod },
            .{ .name = "bin_path", .module = bin_path_mod },
        },
    });

    const git_mod = b.createModule(.{
        .root_source_file = b.path("src/git.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "shell", .module = shell_mod },
            .{ .name = "bin_path", .module = bin_path_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const ripgrep_mod = b.createModule(.{
        .root_source_file = b.path("src/ripgrep.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "config", .module = config_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "bin_path", .module = bin_path_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const location_history_mod = b.createModule(.{
        .root_source_file = b.path("src/location_history.zig"),
        .imports = &.{
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
        },
    });

    const project_manager_mod = b.createModule(.{
        .root_source_file = b.path("src/project_manager.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "config", .module = config_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "file_link", .module = file_link_mod },
            .{ .name = "Buffer", .module = Buffer_mod },
            .{ .name = "tracy", .module = tracy_mod },
            .{ .name = "file_type_config", .module = file_type_config_mod },
            .{ .name = "lsp_config", .module = lsp_config_mod },
            .{ .name = "fuzzig", .module = fuzzig_dep.module("fuzzig") },
            .{ .name = "git", .module = git_mod },
            .{ .name = "VcsStatus", .module = VcsStatus_mod },
            .{ .name = "bin_path", .module = bin_path_mod },
            .{ .name = "file_watcher", .module = file_watcher_mod },
            .{ .name = "FileStore", .module = FileStore_mod },
            .{ .name = "EditorConfig", .module = EditorConfig_mod },
            .{ .name = "EditSet", .module = EditSet_mod },
            .{ .name = "lsp_types", .module = lsp_types_mod },
            .{ .name = "gitignore", .module = gitignore_mod },
        },
    });

    const diff_mod = b.createModule(.{
        .root_source_file = b.path("src/diff.zig"),
        .imports = &.{
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "Buffer", .module = Buffer_mod },
            .{ .name = "tracy", .module = tracy_mod },
            .{ .name = "EditSet", .module = EditSet_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "cbor", .module = cbor_mod },
        },
    });

    const richdoc_mod = b.createModule(.{
        .root_source_file = b.path("src/richdoc/richdoc.zig"),
        .imports = &.{
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "syntax", .module = syntax_mod },
            .{ .name = "syntax_validator", .module = syntax_validator_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
            .{ .name = "build_options", .module = options_mod },
        },
    });

    const text_manip_mod = b.createModule(.{
        .root_source_file = b.path("src/text_manip.zig"),
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });

    const tui_mod = b.createModule(.{
        .root_source_file = b.path("src/tui/tui.zig"),
        .imports = &.{
            .{ .name = "SessionContext", .module = SessionContext_mod },
            .{ .name = "file_watcher", .module = file_watcher_mod },
            .{ .name = "FileStore", .module = FileStore_mod },
            .{ .name = "EditSet", .module = EditSet_mod },
            .{ .name = "soft_root", .module = soft_root_mod },
            .{ .name = "vars", .module = vars_mod },
            .{ .name = "crash", .module = crash_mod },
            .{ .name = "file_link", .module = file_link_mod },
            .{ .name = "renderer", .module = renderer_mod },
            .{ .name = "input", .module = input_mod },
            .{ .name = "MouseEvent", .module = MouseEvent_mod },
            .{ .name = "thespian", .module = thespian_mod },
            .{ .name = "cbor", .module = cbor_mod },
            .{ .name = "cbor_sso", .module = cbor_sso_mod },
            .{ .name = "config", .module = config_mod },
            .{ .name = "gui_config", .module = gui_config_mod },
            .{ .name = "file_type_config", .module = file_type_config_mod },
            .{ .name = "lsp_config", .module = lsp_config_mod },
            .{ .name = "log", .module = log_mod },
            .{ .name = "command", .module = command_mod },
            .{ .name = "EventHandler", .module = EventHandler_mod },
            .{ .name = "location_history", .module = location_history_mod },
            .{ .name = "project_manager", .module = project_manager_mod },
            .{ .name = "syntax", .module = syntax_mod },
            .{ .name = "syntax_validator", .module = syntax_validator_mod },
            .{ .name = "richdoc", .module = richdoc_mod },
            .{ .name = "text_manip", .module = text_manip_mod },
            .{ .name = "argv", .module = argv_mod },
            .{ .name = "Buffer", .module = Buffer_mod },
            .{ .name = "keybind", .module = keybind_mod },
            .{ .name = "shell", .module = shell_mod },
            .{ .name = "ripgrep", .module = ripgrep_mod },
            .{ .name = "theme", .module = themes_dep.module("theme") },
            .{ .name = "themes", .module = themes_dep.module("themes") },
            .{ .name = "vscode_theme", .module = vscode_theme_mod },
            .{ .name = "tracy", .module = tracy_mod },
            .{ .name = "build_options", .module = options_mod },
            .{ .name = "color", .module = color_mod },
            .{ .name = "diff", .module = diff_mod },
            .{ .name = "help.md", .module = help_mod },
            .{ .name = "fuzzig", .module = fuzzig_dep.module("fuzzig") },
            .{ .name = "zeit", .module = zeit_mod },
            .{ .name = "VcsStatus", .module = VcsStatus_mod },
            .{ .name = "bin_path", .module = bin_path_mod },
            .{ .name = "snippet", .module = snippet_mod },
            .{ .name = "lsp_types", .module = lsp_types_mod },
            .{ .name = "time_fmt", .module = time_fmt_mod },
            .{ .name = "Terminal", .module = Terminal_mod },
            .{ .name = "fetch", .module = fetch_mod },
            .{ .name = "dbus", .module = dbus_mod },
            .{ .name = "RcServer", .module = RcServer_mod },
        },
    });

    const c_step: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_mod = c_step.mod;

    const exe_name = switch (renderer) {
        .terminal => "flow",
        .gui => "flow-gui",
        .headless => "flow-headless",
    };

    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
        // .gui uses wio's manifest; .terminal and .headless use ours.
        .win32_manifest = if (renderer != .gui)
            b.path("src/win32/flow.manifest")
        else
            null,
    });

    exe.use_llvm = use_llvm;
    exe.use_lld = use_lld;

    if (target.result.os.tag == .windows) exe.stack_size = 8 * 1024 * 1024;

    if (pie) |value| exe.pie = value;
    exe.root_module.addImport("build_options", options_mod);
    exe.root_module.addImport("soft_root", soft_root_mod);
    exe.root_module.addImport("crash", crash_mod);
    exe.root_module.addImport("file_link", file_link_mod);
    exe.root_module.addImport("flags", flags_dep.module("flags"));
    exe.root_module.addImport("zeit", zeit_mod);
    exe.root_module.addImport("cbor", cbor_mod);
    exe.root_module.addImport("vars", vars_mod);
    exe.root_module.addImport("config", config_mod);
    exe.root_module.addImport("text_manip", text_manip_mod);
    exe.root_module.addImport("argv", argv_mod);
    exe.root_module.addImport("Buffer", Buffer_mod);
    exe.root_module.addImport("tui", tui_mod);
    exe.root_module.addImport("thespian", thespian_mod);
    exe.root_module.addImport("log", log_mod);
    exe.root_module.addImport("tracy", tracy_mod);
    exe.root_module.addImport("renderer", renderer_mod);
    exe.root_module.addImport("input", input_mod);
    exe.root_module.addImport("syntax", syntax_mod);
    exe.root_module.addImport("file_type_config", file_type_config_mod);
    exe.root_module.addImport("color", color_mod);
    exe.root_module.addImport("bin_path", bin_path_mod);
    exe.root_module.addImport("RcClient", RcClient_mod);
    exe.root_module.addImport("Slave", Slave_mod);
    exe.root_module.addImport("regex", regex_mod);
    exe.root_module.addImport("version", b.createModule(.{ .root_source_file = version_file }));
    exe.root_module.addImport("version_info", b.createModule(.{ .root_source_file = version_info_file }));

    exe.root_module.addImport("c", c_mod);

    if (target.result.os.tag == .windows) {
        exe.root_module.addWin32ResourceFile(.{
            .file = b.path("src/win32/flow.rc"),
        });
        if (renderer == .gui) {
            exe.subsystem = .windows;
        }
    }

    if (renderer == .gui) switch (target.result.os.tag) {
        .linux, .freebsd => if (is_native)
            exe.root_module.linkSystemLibrary("GL", .{})
        else if (b.lazyImport(@This(), "flow_gui_headers")) |fv|
            exe.root_module.addObjectFile(fv.stubSharedLib(b, target, optimize, "GL", 1, &fv.gl_stub_symbols).getEmittedBin()),
        .windows => {
            exe.root_module.linkSystemLibrary("d3d11", .{});
            exe.root_module.linkSystemLibrary("dxgi", .{});
            exe.root_module.linkSystemLibrary("dwrite", .{});
            exe.root_module.linkSystemLibrary("d2d1", .{});
            exe.root_module.linkSystemLibrary("ole32", .{});
        },
        .macos => exe.root_module.linkFramework("OpenGL", .{}),
        else => {},
    };

    const exe_install = b.addInstallArtifact(exe, exe_install_options);
    b.getInstallStep().dependOn(&exe_install.step);

    if (renderer == .gui) {
        const resource_dir: std.Build.InstallDir = switch (exe_install_options.dest_dir) {
            .override => |dir| dir,
            .default, .disabled => .bin,
        };
        const resources: []const []const u8 = switch (target.result.os.tag) {
            .macos => &.{
                "contrib/bundle/Contents/Info.plist",
                "contrib/bundle/Contents/Resources/Flow.icns",
            },
            .windows => &.{},
            else => &.{
                "contrib/share/applications/flow-control.desktop",
                "contrib/share/icons/hicolor/192x192/apps/flow-control.png",
            },
        };
        for (resources) |path|
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(path), resource_dir, path).step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    run_step.dependOn(&run_cmd.step);

    const check_exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    check_exe.root_module.addImport("build_options", options_mod);
    check_exe.root_module.addImport("file_link", file_link_mod);
    check_exe.root_module.addImport("soft_root", soft_root_mod);
    check_exe.root_module.addImport("crash", crash_mod);
    check_exe.root_module.addImport("flags", flags_dep.module("flags"));
    check_exe.root_module.addImport("zeit", zeit_mod);
    check_exe.root_module.addImport("cbor", cbor_mod);
    check_exe.root_module.addImport("config", config_mod);
    check_exe.root_module.addImport("vars", vars_mod);
    check_exe.root_module.addImport("text_manip", text_manip_mod);
    check_exe.root_module.addImport("argv", argv_mod);
    check_exe.root_module.addImport("Buffer", Buffer_mod);
    check_exe.root_module.addImport("tui", tui_mod);
    check_exe.root_module.addImport("thespian", thespian_mod);
    check_exe.root_module.addImport("log", log_mod);
    check_exe.root_module.addImport("tracy", tracy_mod);
    check_exe.root_module.addImport("renderer", renderer_mod);
    check_exe.root_module.addImport("input", input_mod);
    check_exe.root_module.addImport("syntax", syntax_mod);
    check_exe.root_module.addImport("file_type_config", file_type_config_mod);
    check_exe.root_module.addImport("color", color_mod);
    check_exe.root_module.addImport("bin_path", bin_path_mod);
    check_exe.root_module.addImport("RcClient", RcClient_mod);
    check_exe.root_module.addImport("Slave", Slave_mod);
    check_exe.root_module.addImport("regex", regex_mod);
    check_exe.root_module.addImport("version", b.createModule(.{ .root_source_file = version_file }));
    check_exe.root_module.addImport("version_info", b.createModule(.{ .root_source_file = version_info_file }));
    check_exe.root_module.addImport("c", c_mod);
    check_step.dependOn(&check_exe.step);

    const tests = b.addTest(.{
        .name = "test-flow",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/tests.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_lld,
        .filters = test_filters,
    });

    tests.pie = pie;
    tests.root_module.addImport("build_options", options_mod);
    tests.root_module.addImport("soft_root", soft_root_mod);
    tests.root_module.addImport("file_link", file_link_mod);
    tests.root_module.addImport("log", log_mod);
    tests.root_module.addImport("Buffer", Buffer_mod);
    tests.root_module.addImport("EventHandler", EventHandler_mod);
    tests.root_module.addImport("color", color_mod);
    tests.root_module.addImport("tui", tui_mod);
    tests.root_module.addImport("EditSet", EditSet_mod);
    tests.root_module.addImport("cbor", cbor_mod);
    tests.root_module.addImport("thespian", thespian_mod);
    tests.root_module.addImport("command", command_mod);
    tests.root_module.addImport("project_manager", project_manager_mod);
    tests.root_module.addImport("regex", regex_mod);
    tests.root_module.addImport("snippet", snippet_mod);
    tests.root_module.addImport("text_manip", text_manip_mod);
    if (install_tests) b.installArtifact(tests);

    const test_run_cmd = b.addRunArtifact(tests);

    test_step.dependOn(&test_run_cmd.step);
    test_step.dependOn(&keybind_test_run_cmd.step);
    test_step.dependOn(&match_test_run_cmd.step);
    test_step.dependOn(&editorconfig_test_run_cmd.step);
    test_step.dependOn(&edit_set_test_run_cmd.step);
    test_step.dependOn(&headless_renderer_test_run_cmd.step);
    test_step.dependOn(&SessionContext_test_run_cmd.step);
    test_step.dependOn(&cbor_sso_test_run_cmd.step);
    test_step.dependOn(&gitignore_test_run_cmd.step);
    if (dbus_test_run_cmd) |cmd| test_step.dependOn(&cmd.step);
    test_step.dependOn(&rc_test_run_cmd.step);
    test_step.dependOn(&file_store_test_run_cmd.step);
    test_step.dependOn(&gitignore_differential_test_run_cmd.step);
    test_step.dependOn(&glyph_constraint_test_run_cmd.step);
    test_step.dependOn(&glyph_atlas_test_run_cmd.step);
    test_step.dependOn(&clipboard_test_run_cmd.step);
    test_step.dependOn(&terminal_screen_test_run_cmd.step);
    test_step.dependOn(&terminal_test_run_cmd.step);
    test_step.dependOn(&terminal_line_store_test_run_cmd.step);
    test_step.dependOn(&terminal_key_test_run_cmd.step);
    test_step.dependOn(&terminal_parser_test_run_cmd.step);
    test_step.dependOn(&terminal_wt_profiles_test_run_cmd.step);
    test_step.dependOn(&terminal_icons_test_run_cmd.step);
    test_step.dependOn(&command_line_test_run_cmd.step);
    test_step.dependOn(&double_mapped_ring_buffer_test_run_cmd.step);
    test_step.dependOn(&chord_key_test_run_cmd.step);
    test_step.dependOn(&fetch_test_run_cmd.step);
    test_step.dependOn(&mouse_event_test_run_cmd.step);
    test_step.dependOn(&syntax_validator_test_run_cmd.step);
    test_step.dependOn(&richdoc_test_run_cmd.step);
    if (stdio_capture_test_run_cmd) |cmd| test_step.dependOn(&cmd.step);

    _ = lint_fmt(b, lint_step);
    b.default_step.dependOn(lint_step);
}

fn lint_fmt(b: *std.Build, lint_step: *std.Build.Step) *std.Build.Step {
    if (lint_fmt_step) |step| return step;
    const lints = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("test"), b.path("build.zig") },
        .exclude_paths = &.{
            b.path("src/gui/gpu/builtin.glsl410.zig"),
            b.path("src/gui/gpu/builtin.hlsl5.zig"),
        },
        .check = true,
    });
    lint_step.dependOn(&lints.step);
    lint_fmt_step = &lints.step;
    return &lints.step;
}

fn gen_version_file(b: *std.Build, mode: []const u8, name: []const u8, args: []const []const u8) std.Build.LazyPath {
    const tool = gen_version_info_tool orelse tool: {
        const tool = b.addExecutable(.{
            .name = "gen_version_info",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/gen_version_info.zig"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });
        gen_version_info_tool = tool;
        break :tool tool;
    };
    const run = b.addRunArtifact(tool);
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    run.addArgs(&.{ mode, if (b.graph.release_mode != .off) "release" else "dev" });
    const output = run.addOutputFileArg(name);
    run.addArgs(args);
    return output;
}

// Work around https://codeberg.org/ziglang/zig/issues/37250
noinline fn isDarwin(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag.isDarwin();
}

fn add_bench(b: *std.Build, bench_step: *std.Build.Step) void {
    // Benchmarks run natively and optimized, whatever the app build mode.
    const target = b.graph.host;
    const vaxis = b.dependency("vaxis", .{
        .target = target,
        .optimize = .ReleaseFast,
    }).module("vaxis");
    const text_manip = b.createModule(.{
        .root_source_file = b.path("src/text_manip.zig"),
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis },
        },
    });
    const bench = b.addExecutable(.{
        .name = "bench-text_manip",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/bench_text_manip.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "text_manip", .module = text_manip },
            },
        }),
    });
    bench_step.dependOn(&b.addRunArtifact(bench).step);
}
