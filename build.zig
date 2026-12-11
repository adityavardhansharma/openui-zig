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

    const unit_tests = b.addTest(.{ .root_module = openui });
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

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
}
