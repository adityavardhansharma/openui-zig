//! Level 2 conformance: replays `interactions.json` against the headless runtime.

const std = @import("std");
const openui = @import("openui");

pub fn run(a: std.mem.Allocator, lib: *const openui.library.Library, program: []const u8, spec_text: []const u8, diffs: *std.ArrayList([]const u8)) !void {
    _ = lib;
    _ = program;
    _ = spec_text;
    try diffs.append(a, "the runtime is not implemented yet");
}
