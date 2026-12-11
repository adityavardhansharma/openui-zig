//! Differential testing against the reference implementation.
//!
//!     openui-diff <corpus.json> <out.json>
//!
//! Reads the same corpus as the reference script (libraries, programs, chunk sizes,
//! prompt options) and writes the same summaries: a batch parse of each program, the
//! summary after every chunk of each streamed parse, and generated prompts. A
//! comparator then diffs the two outputs.

const std = @import("std");
const openui = @import("openui");
const conformance = @import("conformance.zig");
const json = std.json;
const Allocator = std.mem.Allocator;
const Library = openui.library.Library;

fn upper(_: ?*anyopaque, arena: Allocator, args: []const openui.value.Field) anyerror!openui.value.Value {
    const text = for (args) |f| {
        if (std.mem.eql(u8, f.key, "text")) break f.value;
    } else openui.value.Value.null;
    const s = if (text == .null) "" else try text.toString(arena);
    return .{ .string = try std.ascii.allocUpperString(arena, s) };
}

fn writeSummary(w: *std.Io.Writer, summary: []const u8) !void {
    try w.writeAll(summary);
}

/// Renders a result; a failure becomes a summary that names it, so one bad case does not
/// hide the rest of the run.
fn summarize(a: Allocator, lib: *const Library, result: *const openui.parser.ParseResult, id: []const u8) ![]const u8 {
    const rendered = conformance.render(a, lib, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ id, @errorName(err) });
        return try std.fmt.allocPrint(a, "{{\"zigError\":\"{s}\",\"errors\":[]}}", .{@errorName(err)});
    };
    return rendered.text;
}

fn promptOptions(a: Allocator, v: json.Value) !openui.prompt.Options {
    var o: openui.prompt.Options = .{};
    if (v != .object) return o;
    const flag = struct {
        fn get(obj: json.Value, k: []const u8) ?bool {
            const x = obj.object.get(k) orelse return null;
            return if (x == .bool) x.bool else null;
        }
    }.get;
    o.tool_calls = flag(v, "toolCalls");
    o.bindings = flag(v, "bindings");
    o.builtin_functions = flag(v, "builtinFunctions");
    o.edit_mode = flag(v, "editMode") orelse false;
    o.inline_mode = flag(v, "inlineMode") orelse false;
    if (v.object.get("preamble")) |p| if (p == .string) {
        o.preamble = p.string;
    };
    const strings = struct {
        fn list(al: Allocator, obj: json.Value, k: []const u8) ![]const []const u8 {
            const x = obj.object.get(k) orelse return &.{};
            if (x != .array) return &.{};
            const out = try al.alloc([]const u8, x.array.items.len);
            for (x.array.items, out) |item, *s| s.* = if (item == .string) item.string else "";
            return out;
        }
    }.list;
    o.examples = try strings(a, v, "examples");
    o.tool_examples = try strings(a, v, "toolExamples");
    o.additional_rules = try strings(a, v, "additionalRules");
    if (v.object.get("tools")) |tools| if (tools == .array) {
        const out = try a.alloc(openui.prompt.Tool, tools.array.items.len);
        for (tools.array.items, out) |t, *o2| o2.* = switch (t) {
            .string => |s| .{ .name = s },
            else => .{ .spec = .{
                .name = if (t.object.get("name")) |n| n.string else "",
                .description = if (t.object.get("description")) |d| (if (d == .string) d.string else null) else null,
                .input_schema = t.object.get("inputSchema"),
                .output_schema = t.object.get("outputSchema"),
            } },
        };
        o.tools = out;
    };
    return o;
}

/// The byte offset `units` UTF-16 code units after `start` (a pair counts two, and is
/// never split).
fn utf16Advance(text: []const u8, start: usize, units: usize) usize {
    var i = start;
    var n: usize = 0;
    while (i < text.len and n < units) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i = @min(text.len, i + len);
    }
    return i;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const corpus_path = args.next() orelse return error.Usage;
    const out_path = args.next() orelse return error.Usage;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const corpus = try json.parseFromSliceLeaky(json.Value, arena, try cwd.readFileAlloc(io, corpus_path, arena, .limited(1 << 30)), .{});

    var libs: std.StringHashMapUnmanaged(Library) = .empty;
    var it = corpus.object.get("libraries").?.object.iterator();
    while (it.next()) |e| {
        var lib = try Library.fromSpecJson(gpa, try cwd.readFileAlloc(io, e.value_ptr.string, arena, .limited(1 << 24)));
        lib.setFunction("Upper", .{ .call = upper }) catch {};
        try libs.put(arena, e.key_ptr.*, lib);
    }
    defer {
        var li = libs.valueIterator();
        while (li.next()) |l| l.deinit();
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeByte('{');
    for (corpus.object.get("cases").?.array.items, 0..) |c, ci| {
        var case_arena: std.heap.ArenaAllocator = .init(gpa);
        defer case_arena.deinit();
        const a = case_arena.allocator();
        const lib = libs.getPtr(c.object.get("library").?.string).?;
        if (ci > 0) try w.writeByte(',');
        try json.Stringify.encodeJsonString(c.object.get("id").?.string, .{}, w);
        try w.writeByte(':');
        if (std.mem.eql(u8, c.object.get("kind").?.string, "prompt")) {
            const text = try openui.prompt.generate(a, lib, try promptOptions(a, c.object.get("options") orelse .null));
            try w.writeAll("{\"prompt\":");
            try json.Stringify.encodeJsonString(text, .{}, w);
            try w.writeByte('}');
            continue;
        }
        const text = c.object.get("text").?.string;
        const batch = try openui.parser.parse(a, lib, text);
        try w.writeAll("{\"batch\":");
        try writeSummary(w, try summarize(a, lib, &batch, c.object.get("id").?.string));
        try w.writeAll(",\"streams\":{");
        if (c.object.get("chunkSizes")) |sizes| for (sizes.array.items, 0..) |sv, si| {
            const size: usize = @intCast(sv.integer);
            if (si > 0) try w.writeByte(',');
            try w.print("\"{d}\":[", .{size});
            var p: openui.parser.StreamParser = .init(a, lib);
            var i: usize = 0;
            var first = true;
            while (i < text.len) {
                // Chunks of `size` UTF-16 units, as the reference slices JavaScript strings.
                const end = utf16Advance(text, i, size);
                defer i = end;
                const last = end == text.len;
                const result = try p.push(text[i..end], last);
                if (!first) try w.writeByte(',');
                first = false;
                try writeSummary(w, try summarize(a, lib, &result, c.object.get("id").?.string));
            }
            try w.writeByte(']');
        };
        try w.writeAll("}}");
    }
    try w.writeByte('}');
    try cwd.writeFile(io, .{ .sub_path = out_path, .data = out.written() });
}
