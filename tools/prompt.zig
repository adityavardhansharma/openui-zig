//! Prints the system prompt for a LibrarySpec.
//!
//!     zig build prompt -- library.json [--tools] [--bindings] [--edit] [--inline]
//!
//! The output is what a host sends as the system message before asking a model for
//! OpenUI Lang (prompt.md, section 4).

const std = @import("std");
const openui = @import("openui");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    var path: ?[]const u8 = null;
    var options: openui.prompt.Options = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--tools")) options.tool_calls = true else if (std.mem.eql(u8, arg, "--bindings")) options.bindings = true else if (std.mem.eql(u8, arg, "--edit")) options.edit_mode = true else if (std.mem.eql(u8, arg, "--inline")) options.inline_mode = true else path = arg;
    }
    const spec_path = path orelse {
        std.debug.print("usage: openui-prompt <library.json> [--tools] [--bindings] [--edit] [--inline]\n", .{});
        std.process.exit(2);
    };
    const text = try std.Io.Dir.cwd().readFileAlloc(io, spec_path, gpa, .limited(1 << 24));
    defer gpa.free(text);
    var lib = try openui.library.Library.fromSpecJson(gpa, text);
    defer lib.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    try openui.prompt.write(&out.interface, arena.allocator(), &lib, options);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}
