//! Runs the OpenUI conformance fixtures (spec/fixtures/1.0) against this client.
//!
//!     zig build conformance                 # the vendored suite
//!     zig build conformance -Dfixtures=<path>   # another copy
//!
//! Level 1 (program) cases parse `input.oui` (or stream `chunks.json`, or merge
//! `patch.oui`), evaluate the tree at stream end, and diff the canonical summary with
//! `expected.json`. Level 2 (interaction) cases replay `interactions.json` through the
//! headless runtime. The comparison rules are those of the fixtures README.

const std = @import("std");
const openui = @import("openui");
const Allocator = std.mem.Allocator;
const json = std.json;
const Io = std.Io;
const Value = openui.value.Value;
const Field = openui.value.Field;
const Library = openui.library.Library;

const interactions = @import("interactions.zig");

// ─── The test library's function ────────────────────────────────────────────

/// `@Upper(text)`: the text in upper case. library.json declares it; a runner supplies it.
fn upper(_: ?*anyopaque, arena: Allocator, args: []const Field) anyerror!Value {
    const text = for (args) |f| {
        if (std.mem.eql(u8, f.key, "text")) break f.value;
    } else Value.null;
    const s = if (text == .null) "" else try text.toString(arena);
    const out = try arena.alloc(u8, s.len);
    for (s, out) |c, *o| o.* = std.ascii.toUpper(c);
    return .{ .string = out };
}

pub fn loadLibrary(gpa: Allocator, io: Io, dir: Io.Dir) !Library {
    const text = try dir.readFileAlloc(io, "library.json", gpa, .limited(1 << 20));
    defer gpa.free(text);
    var lib = try Library.fromSpecJson(gpa, text);
    try lib.setFunction("Upper", .{ .call = upper });
    return lib;
}

// ─── Evaluation at stream end ───────────────────────────────────────────────

/// At stream end no fetch has returned: a query reads its defaults, a mutation is idle.
const EndScope = struct {
    result: *const openui.parser.ParseResult,
    ctx: *const openui.eval.Context,

    fn getState(ptr: ?*anyopaque, name: []const u8) Value {
        const self: *const EndScope = @ptrCast(@alignCast(ptr.?));
        return self.result.stateDefault(name) orelse .null;
    }

    fn resolveRef(ptr: ?*anyopaque, name: []const u8) Value {
        const self: *const EndScope = @ptrCast(@alignCast(ptr.?));
        if (self.result.query(name)) |q| {
            const d = q.defaults orelse return .null;
            return openui.eval.evaluate(self.ctx, d) catch .null;
        }
        if (self.result.mutation(name) != null) {
            const idle = [_]Field{
                .{ .key = "status", .value = .{ .string = "idle" } },
                .{ .key = "data", .value = .null },
                .{ .key = "error", .value = .null },
            };
            return .{ .object = &idle };
        }
        return .null;
    }
};

pub const Rendered = struct {
    summary: json.Value,
    /// The summary as written, before parsing.
    text: []const u8,
    tree: ?*openui.value.Element,
};

pub fn render(a: Allocator, lib: *const Library, result: *const openui.parser.ParseResult) !Rendered {
    var ctx: openui.eval.Context = .{ .arena = a, .lib = lib };
    var scope: EndScope = .{ .result = result, .ctx = &ctx };
    ctx.scope = .{ .ptr = @ptrCast(&scope), .get_state = EndScope.getState, .resolve_ref = EndScope.resolveRef };
    var runtime_errors: std.ArrayList(openui.errors.Error) = .empty;
    const tree = try openui.eval.evaluateRoot(&ctx, result.root, result.root_expression, &runtime_errors);
    var aw: Io.Writer.Allocating = .init(a);
    try openui.summary.writeProgram(&aw.writer, &ctx, result, tree, runtime_errors.items);
    return .{ .summary = try json.parseFromSliceLeaky(json.Value, a, aw.written(), .{}), .text = aw.written(), .tree = tree };
}

// ─── Comparison ─────────────────────────────────────────────────────────────

fn number(v: json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Deep equality of JSON values; object key order does not matter.
pub fn same(a: json.Value, b: json.Value) bool {
    if (number(a)) |x| return if (number(b)) |y| x == y else false;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .string => |s| std.mem.eql(u8, s, b.string),
        .array => |xs| xs.items.len == b.array.items.len and for (xs.items, b.array.items) |x, y| {
            if (!same(x, y)) break false;
        } else true,
        .object => |o| o.count() == b.object.count() and blk: {
            var it = o.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse break :blk false;
                if (!same(e.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn field(v: json.Value, key: []const u8) json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

/// Each expected entry claims one actual entry that agrees on the keys it lists (an
/// absent key matches null). Entries listing more keys go first.
fn claims(a: Allocator, expected: []const json.Value, actual: []const json.Value) !bool {
    const sorted = try a.dupe(json.Value, expected);
    std.sort.insertion(json.Value, sorted, {}, struct {
        fn gt(_: void, x: json.Value, y: json.Value) bool {
            return x.object.count() > y.object.count();
        }
    }.gt);
    const used = try a.alloc(bool, actual.len);
    @memset(used, false);
    for (sorted) |e| {
        const found = for (actual, 0..) |act, i| {
            if (used[i]) continue;
            var it = e.object.iterator();
            const ok = while (it.next()) |kv| {
                if (!same(kv.value_ptr.*, field(act, kv.key_ptr.*))) break false;
            } else true;
            if (ok) {
                used[i] = true;
                break true;
            }
        } else false;
        if (!found) return false;
    }
    return true;
}

fn sameSet(a: json.Value, b: json.Value) bool {
    if (a != .array or b != .array) return same(a, b);
    for (a.array.items) |x| {
        if (!contains(b.array.items, x)) return false;
    }
    for (b.array.items) |x| {
        if (!contains(a.array.items, x)) return false;
    }
    return true;
}

fn contains(list: []const json.Value, x: json.Value) bool {
    for (list) |y| if (same(x, y)) return true;
    return false;
}

const Diffs = std.ArrayList([]const u8);

fn stringify(a: Allocator, v: json.Value) []const u8 {
    return json.Stringify.valueAlloc(a, v, .{}) catch "?";
}

fn check(a: Allocator, label: []const u8, expected: json.Value, actual: json.Value, statements: ?json.Value, diffs: *Diffs) !void {
    const keys = [_][]const u8{ "root", "errors", "unresolved", "orphans", "incomplete", "state", "statements", "errorObjects" };
    for (keys) |key| {
        const optional = std.mem.eql(u8, key, "state") or std.mem.eql(u8, key, "statements") or std.mem.eql(u8, key, "errorObjects");
        const want_opt = if (expected == .object) expected.object.get(key) else null;
        if (want_opt == null and optional) continue;
        const want = want_opt orelse json.Value.null;
        const got = if (std.mem.eql(u8, key, "statements")) (statements orelse json.Value.null) else field(actual, key);
        const ok = if (std.mem.eql(u8, key, "errors"))
            want == .array and got == .array and want.array.items.len == got.array.items.len and try claims(a, want.array.items, got.array.items)
        else if (std.mem.eql(u8, key, "errorObjects"))
            want == .array and got == .array and try claims(a, want.array.items, got.array.items)
        else if (std.mem.eql(u8, key, "unresolved") or std.mem.eql(u8, key, "orphans"))
            sameSet(want, got)
        else
            same(want, got);
        if (!ok) try diffs.append(a, try std.fmt.allocPrint(a, "{s}{s}: expected {s}, got {s}", .{ label, key, stringify(a, want), stringify(a, got) }));
    }
}

// ─── Running cases ──────────────────────────────────────────────────────────

const Case = struct {
    id: []const u8,
    dir: Io.Dir,
};

fn readOptional(a: Allocator, io: Io, dir: Io.Dir, name: []const u8) !?[]const u8 {
    return dir.readFileAlloc(io, name, a, .limited(1 << 22)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}

/// `^(\$?\w+)\s*=(?!=)` on each line of the merged program.
fn statementNames(a: Allocator, text: []const u8) !json.Value {
    var arr: json.Array = .init(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var i: usize = 0;
        if (i < line.len and line[i] == '$') i += 1;
        const start = i;
        while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
        if (i == start or (start == 1 and i == 1)) continue;
        const name = line[0..i];
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i < line.len and line[i] == '=' and !(i + 1 < line.len and line[i + 1] == '=')) try arr.append(.{ .string = name });
    }
    return .{ .array = arr };
}

fn runProgram(a: Allocator, io: Io, lib: *const Library, c: Case, diffs: *Diffs) !void {
    const expected = try json.parseFromSliceLeaky(json.Value, a, (try readOptional(a, io, c.dir, "expected.json")).?, .{});
    const roundtrip = std.mem.indexOf(u8, c.id, "-roundtrip-") != null;

    if (try readOptional(a, io, c.dir, "chunks.json")) |chunks_text| {
        const chunks = try json.parseFromSliceLeaky([]const []const u8, a, chunks_text, .{});
        var stream: openui.parser.StreamParser = .init(a, lib);
        var streamed: openui.parser.ParseResult = .{};
        for (chunks, 0..) |chunk, i| streamed = try stream.push(chunk, i == chunks.len - 1);
        try check(a, "streamed ", expected, (try render(a, lib, &streamed)).summary, null, diffs);
        const joined = try std.mem.concat(a, u8, chunks);
        const batch = try openui.parser.parse(a, lib, joined);
        try check(a, "batch ", expected, (try render(a, lib, &batch)).summary, null, diffs);
        return;
    }

    const input = (try readOptional(a, io, c.dir, "input.oui")).?;
    if (try readOptional(a, io, c.dir, "patch.oui")) |patch| {
        const merged = try openui.merge.merge(a, input, patch, "root");
        const result = try openui.parser.parse(a, lib, merged);
        try check(a, "", expected, (try render(a, lib, &result)).summary, try statementNames(a, merged), diffs);
        return;
    }

    const result = try openui.parser.parse(a, lib, input);
    const rendered = try render(a, lib, &result);
    try check(a, "", expected, rendered.summary, null, diffs);

    if (roundtrip) if (rendered.tree) |tree| {
        const text = try openui.serialize.serialize(a, lib, tree, &.{});
        const again = try openui.parser.parse(a, lib, text);
        const back = try render(a, lib, &again);
        if (!same(field(back.summary, "root"), field(expected, "root")))
            try diffs.append(a, try std.fmt.allocPrint(a, "roundtrip: {s} parses to {s}", .{ text, stringify(a, field(back.summary, "root")) }));
    };
}

fn runValidation(a: Allocator, text: []const u8, diffs: *Diffs) !void {
    const doc = try json.parseFromSliceLeaky(json.Value, a, text, .{});
    for (field(doc, "cases").array.items, 0..) |case, i| {
        const rules = try openui.rules.parse(a, try Value.fromJson(a, field(case, "rules")));
        const message = try openui.rules.validate(a, try Value.fromJson(a, field(case, "value")), rules);
        const valid = field(case, "valid").bool;
        if ((message == null) != valid)
            try diffs.append(a, try std.fmt.allocPrint(a, "case {d} {s} {s}: got {s}", .{ i, stringify(a, field(case, "rules")), stringify(a, field(case, "value")), message orelse "valid" }));
    }
}

fn sortedSubdirs(a: Allocator, io: Io, dir: Io.Dir) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try names.append(a, try a.dupe(u8, entry.name));
    }
    std.sort.insertion([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return names.items;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const fixtures_path = args.next() orelse "spec/fixtures/1.0";

    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    var root = try Io.Dir.cwd().openDir(io, fixtures_path, .{ .iterate = true });
    defer root.close(io);
    var lib = try loadLibrary(gpa, io, root);
    defer lib.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const listing = arena_state.allocator();

    var passed: usize = 0;
    var failed: usize = 0;
    var passed_l2: usize = 0;
    var failed_l2: usize = 0;

    for (try sortedSubdirs(listing, io, root)) |area| {
        var area_dir = try root.openDir(io, area, .{ .iterate = true });
        defer area_dir.close(io);
        for (try sortedSubdirs(listing, io, area_dir)) |name| {
            var case_arena: std.heap.ArenaAllocator = .init(gpa);
            defer case_arena.deinit();
            const a = case_arena.allocator();
            const id = try std.fmt.allocPrint(a, "{s}/{s}", .{ area, name });
            var case_dir = try area_dir.openDir(io, name, .{});
            defer case_dir.close(io);
            const c: Case = .{ .id = id, .dir = case_dir };

            var diffs: Diffs = .empty;
            if (try readOptional(a, io, case_dir, "validation.json")) |v| {
                try runValidation(a, v, &diffs);
            } else {
                try runProgram(a, io, &lib, c, &diffs);
            }
            if (diffs.items.len == 0) {
                passed += 1;
                try out.print("  pass  {s}\n", .{id});
            } else {
                failed += 1;
                try out.print("  FAIL  {s}\n", .{id});
                for (diffs.items) |d| try out.print("          {s}\n", .{d});
            }

            if (try readOptional(a, io, case_dir, "interactions.json")) |spec_text| {
                const input = (try readOptional(a, io, case_dir, "input.oui")).?;
                var l2: Diffs = .empty;
                try interactions.run(a, &lib, input, spec_text, &l2);
                if (l2.items.len == 0) {
                    passed_l2 += 1;
                    try out.print("  pass  {s} (interactions)\n", .{id});
                } else {
                    failed_l2 += 1;
                    try out.print("  FAIL  {s} (interactions)\n", .{id});
                    for (l2.items) |d| try out.print("          {s}\n", .{d});
                }
            }
        }
    }

    try out.print(
        \\
        \\Level 1 (program):     {d}/{d} passed
        \\Level 2 (interaction): {d}/{d} passed
        \\
    , .{ passed, passed + failed, passed_l2, passed_l2 + failed_l2 });
    try out.flush();
    if (failed + failed_l2 > 0) std.process.exit(1);
}
