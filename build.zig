const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The language core: parser, streaming parser, evaluator, runtime. No dependencies.
    const openui = b.addModule("openui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Renderer-independent UI support shared by every surface. No dependencies.
    const openui_ui = b.addModule("openui-ui", .{
        .root_source_file = b.path("renderers/ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "openui", .module = openui }},
    });

    // The terminal surface: pure Zig, no C.
    const openui_tui = b.addModule("openui-tui", .{
        .root_source_file = b.path("renderers/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "openui", .module = openui },
            .{ .name = "openui-ui", .module = openui_ui },
        },
    });

    // The Intelligent UI library (embedded LibrarySpec and its functions).
    const intelligent_ui = b.addModule("intelligent-ui", .{
        .root_source_file = b.path("libraries/intelligent-ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "openui", .module = openui }},
    });

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = openui })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = openui_ui })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = openui_tui })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = intelligent_ui })).step);

    // The OpenUI 1.0 conformance suite.
    const conformance = b.addExecutable(.{
        .name = "openui-conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/conformance.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "openui", .module = openui }},
        }),
    });
    b.installArtifact(conformance);
    const run_conformance = b.addRunArtifact(conformance);
    run_conformance.setCwd(b.path("."));
    const fixtures = b.option([]const u8, "fixtures", "Conformance fixture folder (default: spec/fixtures/1.0)") orelse "spec/fixtures/1.0";
    run_conformance.addArg(fixtures);
    const conformance_step = b.step("conformance", "Run the OpenUI 1.0 conformance fixtures");
    conformance_step.dependOn(&run_conformance.step);

    // Prints the system prompt for a LibrarySpec.
    const prompt_tool = b.addExecutable(.{
        .name = "openui-prompt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/prompt.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "openui", .module = openui }},
        }),
    });
    b.installArtifact(prompt_tool);

    // Parses a program against a library and prints the tree and errors.
    const check_tool = b.addExecutable(.{
        .name = "openui-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "openui", .module = openui }},
        }),
    });
    b.installArtifact(check_tool);

    // The core API in one program (the README's snippets).
    const core_example = b.addExecutable(.{
        .name = "example-core",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/core.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "openui", .module = openui }},
        }),
    });
    b.installArtifact(core_example);
    const run_core = b.step("run-core", "Run the core API example");
    run_core.dependOn(&b.addRunArtifact(core_example).step);

    // Differential testing against the reference implementation (see tools/diff.zig).
    const diff_tool = b.addExecutable(.{
        .name = "openui-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/diff.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "openui", .module = openui }},
        }),
    });
    b.installArtifact(diff_tool);

    // The terminal demo: streams a program into the full-screen viewer.
    const tui_demo = b.addExecutable(.{
        .name = "openui-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/tui.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "openui", .module = openui },
                .{ .name = "openui-tui", .module = openui_tui },
                .{ .name = "intelligent-ui", .module = intelligent_ui },
            },
        }),
    });
    b.installArtifact(tui_demo);
    const run_tui = b.addRunArtifact(tui_demo);
    run_tui.setCwd(b.path("."));
    const program = b.option([]const u8, "program", "A .oui program for run-tui and run-desktop (default: the showcase)");
    run_tui.addArg(program orelse "examples/programs/weather.oui");
    b.step("run-tui", "Stream a program into the terminal viewer (-Dprogram=<file.oui>)").dependOn(&run_tui.step);

    // Renders a program in the terminal renderer and prints the screen.
    const snapshot = b.addExecutable(.{
        .name = "openui-snapshot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/snapshot.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "openui-tui", .module = openui_tui },
                .{ .name = "intelligent-ui", .module = intelligent_ui },
            },
        }),
    });
    b.installArtifact(snapshot);

    // The desktop surface (dvui on the Zig wio backend). Fetched only when needed.
    if (b.lazyDependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .wio,
        .freetype = false,
        .@"tree-sitter" = false,
        .@"tiny-file-dialogs" = false,
    })) |dvui_dep| {
        const openui_dvui = b.addModule("openui-dvui", .{
            .root_source_file = b.path("renderers/dvui/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "openui", .module = openui },
                .{ .name = "openui-ui", .module = openui_ui },
                .{ .name = "dvui", .module = dvui_dep.module("dvui_wio") },
            },
        });
        const desktop = b.addExecutable(.{
            .name = "openui-desktop",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/desktop.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "openui", .module = openui },
                    .{ .name = "openui-dvui", .module = openui_dvui },
                    .{ .name = "openui-ui", .module = openui_ui },
                    .{ .name = "intelligent-ui", .module = intelligent_ui },
                    .{ .name = "dvui", .module = dvui_dep.module("dvui_wio") },
                    .{ .name = "wio-backend", .module = dvui_dep.module("wio") },
                },
            }),
        });
        const install_desktop = b.addInstallArtifact(desktop, .{});
        b.step("desktop", "Build the desktop app (openui-desktop)").dependOn(&install_desktop.step);
        const run_desktop = b.addRunArtifact(desktop);
        run_desktop.setCwd(b.path("."));
        run_desktop.addArg(program orelse "showcase");
        b.step("run-desktop", "Stream a program into the desktop window (-Dprogram=<file.oui>)").dependOn(&run_desktop.step);
    }
}
