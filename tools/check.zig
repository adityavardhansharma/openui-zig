//! Parses an OpenUI Lang program against a LibrarySpec and prints what a client sees:
//! the rendered tree in canonical form, the errors, unresolved names and orphans.
//!
//!     openui-check <library.json> <program.oui> [--stream N]
//!
//! `--stream N` feeds the program N bytes at a time and prints the tree after every
//! chunk, to watch a response stream.

const std = @import("std");
const openui = @import("openui");
const Value = openui.value.Value;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const lib_path = args.next() orelse return usage();
    const program_path = args.next() orelse return usage();
    var chunk: ?usize = null;
    if (args.next()) |flag| {
        if (!std.mem.eql(u8, flag, "--stream")) return usage();
        chunk = std.fmt.parseInt(usize, args.next() orelse return usage(), 10) catch return usage();
    }

    const cwd = std.Io.Dir.cwd();
    const spec = try cwd.readFileAlloc(io, lib_path, gpa, .limited(1 << 24));
    defer gpa.free(spec);
    const program = try cwd.readFileAlloc(io, program_path, gpa, .limited(1 << 24));
    defer gpa.free(program);
    var lib = try openui.library.Library.fromSpecJson(gpa, spec);
    defer lib.deinit();

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    const w = &out.interface;

    var rt: openui.runtime.Runtime = .init(gpa, &lib, .{});
    defer rt.deinit();
    if (chunk) |n| {
        var at: usize = 0;
        while (at < program.len) {
            at = @min(program.len, at + n);
            try rt.update(program[0..at], at < program.len);
            try w.print("── {d}/{d} bytes\n", .{ at, program.len });
            try printTree(w, &rt);
        }
    } else {
        try rt.update(program, false);
        try printTree(w, &rt);
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const errs = try rt.errorList(arena.allocator());
    try w.print("\nerrors ({d}):\n", .{errs.len});
    for (errs) |e| {
        try w.writeAll("  ");
        try e.writeJson(w);
        try w.writeByte('\n');
    }
    if (rt.result.unresolved.len > 0) try w.print("unresolved: {s}\n", .{try std.mem.join(arena.allocator(), ", ", rt.result.unresolved)});
    if (rt.result.orphaned.len > 0) try w.print("orphans: {s}\n", .{try std.mem.join(arena.allocator(), ", ", rt.result.orphaned)});
    try w.flush();
}

fn printTree(w: *std.Io.Writer, rt: *openui.runtime.Runtime) !void {
    const tree = try rt.tree() orelse {
        try w.writeAll("(nothing renders)\n");
        return;
    };
    try printElement(w, tree, 0);
}

fn printElement(w: *std.Io.Writer, e: *const openui.value.Element, depth: usize) std.Io.Writer.Error!void {
    try w.splatByteAll(' ', depth * 2);
    try w.print("{s}", .{e.type_name});
    if (e.statement_id) |id| try w.print("  ⟵ {s}", .{id});
    try w.writeByte('\n');
    for (e.props) |p| {
        if (p.value == .null) continue;
        if (isTree(p.value)) {
            try w.splatByteAll(' ', depth * 2 + 2);
            try w.print("{s}:\n", .{p.key});
            try printChildren(w, p.value, depth + 2);
            continue;
        }
        try w.splatByteAll(' ', depth * 2 + 2);
        try w.print("{s} = ", .{p.key});
        try p.value.writeJson(w);
        try w.writeByte('\n');
    }
}

fn isTree(v: Value) bool {
    return switch (v) {
        .element => true,
        .array => |items| for (items) |i| {
            if (i == .element) break true;
        } else false,
        else => false,
    };
}

fn printChildren(w: *std.Io.Writer, v: Value, depth: usize) std.Io.Writer.Error!void {
    switch (v) {
        .element => |e| try printElement(w, e, depth),
        .array => |items| for (items) |i| {
            if (i == .element) try printElement(w, i.element, depth) else {
                try w.splatByteAll(' ', depth * 2);
                try i.writeJson(w);
                try w.writeByte('\n');
            }
        },
        else => {},
    }
}

fn usage() void {
    std.debug.print("usage: openui-check <library.json> <program.oui> [--stream N]\n", .{});
    std.process.exit(2);
}
