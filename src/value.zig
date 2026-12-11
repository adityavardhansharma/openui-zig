//! Runtime values (language.md, section 3.1).
//!
//! A `Value` is what a prop, a state variable, or an expression holds: JSON-like data,
//! a component instance (`Element`), an action plan, a two-way binding, or a runtime
//! expression still waiting to be evaluated. Values are immutable and arena-allocated;
//! operations that change one build a new one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const ecma = @import("ecma.zig");

pub const Field = struct {
    key: []const u8,
    value: Value,
};

/// A component instance: its type and named props, in schema order.
pub const Element = struct {
    type_name: []const u8,
    props: []const Field,
    /// The statement this element was written in, when it has one.
    statement_id: ?[]const u8 = null,
    /// Materialized from a statement that needed implicit closing.
    partial: bool = false,
    /// Some prop still holds a runtime expression.
    has_dynamic: bool = true,

    pub fn prop(e: *const Element, name: []const u8) ?Value {
        for (e.props) |f| if (std.mem.eql(u8, f.key, name)) return f.value;
        return null;
    }
};

/// One action of a plan (language.md, section 6.3).
pub const Step = union(enum) {
    run: struct { statement_id: []const u8, kind: ast.RefKind },
    to_assistant: struct { message: []const u8, context: ?Value },
    open_url: struct { url: []const u8 },
    /// `value` is evaluated when the action runs.
    set: struct { target: []const u8, value: *const ast.Node },
    reset: struct { targets: []const []const u8 },
    custom: struct { name: []const u8, params: []const Field },
};

pub const ActionPlan = struct {
    steps: []const Step,
};

/// A prop bound two-way to `$target`. Writing `v` stores `expr` evaluated with `$value = v`.
pub const Binding = struct {
    target: []const u8,
    expr: *const ast.Node,
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    array: []const Value,
    object: []const Field,
    element: *Element,
    plan: *const ActionPlan,
    binding: Binding,
    /// A runtime expression (state, operators, built-ins) evaluated at render time.
    expr: *const ast.Node,

    /// Builds an object from fields in source order, as a JavaScript object literal does:
    /// a repeated key keeps its first position and takes its last value.
    pub fn objectFrom(arena: Allocator, fields: []const Field) Allocator.Error!Value {
        var out: std.ArrayList(Field) = .empty;
        // At least one slot, so even an empty object has its own address (identity).
        try out.ensureTotalCapacity(arena, @max(fields.len, 1));
        for (fields) |f| {
            for (out.items) |*existing| {
                if (std.mem.eql(u8, existing.key, f.key)) {
                    existing.value = f.value;
                    break;
                }
            } else out.appendAssumeCapacity(f);
        }
        return .{ .object = out.items };
    }

    pub fn isNull(v: Value) bool {
        return v == .null;
    }

    pub fn get(v: Value, key: []const u8) ?Value {
        return switch (v) {
            .object => |fields| for (fields) |f| {
                if (std.mem.eql(u8, f.key, key)) break f.value;
            } else null,
            else => null,
        };
    }

    /// JavaScript ToBoolean.
    pub fn truthy(v: Value) bool {
        return switch (v) {
            .null => false,
            .boolean => |b| b,
            .number => |x| x != 0 and !std.math.isNan(x),
            .string => |s| s.len > 0,
            else => true,
        };
    }

    /// OpenUI `toNumber`: a number is itself, a string parses (or is 0), `true` is 1,
    /// everything else is 0. NaN never appears.
    pub fn toNumber(v: Value) f64 {
        return switch (v) {
            .number => |x| x,
            .string => |s| blk: {
                const x = ecma.stringToNumber(s);
                break :blk if (std.math.isNan(x)) 0 else x;
            },
            .boolean => |b| if (b) 1 else 0,
            else => 0,
        };
    }

    /// True for values JavaScript treats as objects (not primitives).
    pub fn isObjectLike(v: Value) bool {
        return switch (v) {
            .array, .object, .element, .plan, .binding, .expr => true,
            else => false,
        };
    }

    /// JavaScript `String(v)`.
    pub fn writeString(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (v) {
            .null => try w.writeAll("null"),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .number => |x| try ecma.formatNumber(w, x),
            .string => |s| try w.writeAll(s),
            .array => |items| for (items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                if (item != .null) try item.writeString(w);
            },
            else => try w.writeAll("[object Object]"),
        }
    }

    /// JavaScript `String(v)`, allocated in `arena` (or borrowed for strings).
    pub fn toString(v: Value, arena: Allocator) Allocator.Error![]const u8 {
        switch (v) {
            .string => |s| return s,
            .null => return "null",
            .boolean => |b| return if (b) "true" else "false",
            else => {},
        }
        var aw: std.Io.Writer.Allocating = .init(arena);
        v.writeString(&aw.writer) catch return error.OutOfMemory;
        return aw.written();
    }

    /// A fresh array or object slice of `n` items. Zero-length allocations share one
    /// address in Zig, but two empty arrays are distinct objects in JavaScript (`[] == []`
    /// is false), so composite values always get their own allocation.
    pub fn allocItems(comptime T: type, arena: Allocator, n: usize) Allocator.Error![]T {
        const buf = try arena.alloc(T, @max(n, 1));
        return buf[0..n];
    }

    /// Identity, as JavaScript `Object.is`: primitives by value, others by reference.
    pub fn identical(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .boolean => |x| x == b.boolean,
            .number => |x| x == b.number or (std.math.isNan(x) and std.math.isNan(b.number)),
            .string => |s| std.mem.eql(u8, s, b.string),
            .array => |x| x.ptr == b.array.ptr and x.len == b.array.len,
            .object => |x| x.ptr == b.object.ptr and x.len == b.object.len,
            .element => |x| x == b.element,
            .plan => |x| x == b.plan,
            .binding => |x| std.mem.eql(u8, x.target, b.binding.target) and x.expr == b.binding.expr,
            .expr => |x| x == b.expr,
        };
    }

    /// JavaScript `==` (IsLooselyEqual) for OpenUI values.
    pub fn looseEquals(a: Value, b: Value, scratch: Allocator) bool {
        const ta = std.meta.activeTag(a);
        const tb = std.meta.activeTag(b);
        if (ta == tb) return switch (a) {
            .number => |x| x == b.number,
            .string => |s| std.mem.eql(u8, s, b.string),
            .boolean => |x| x == b.boolean,
            .null => true,
            else => identical(a, b),
        };
        if (a == .null or b == .null) return false;
        if (a == .boolean) return looseEquals(.{ .number = if (a.boolean) 1 else 0 }, b, scratch);
        if (b == .boolean) return looseEquals(a, .{ .number = if (b.boolean) 1 else 0 }, scratch);
        if (a == .number and b == .string) return a.number == ecma.stringToNumber(b.string);
        if (a == .string and b == .number) return ecma.stringToNumber(a.string) == b.number;
        // An object against a primitive compares its primitive form (its string).
        if (a.isObjectLike() and !b.isObjectLike()) {
            const s = a.toString(scratch) catch return false;
            return looseEquals(.{ .string = s }, b, scratch);
        }
        if (b.isObjectLike() and !a.isObjectLike()) {
            const s = b.toString(scratch) catch return false;
            return looseEquals(a, .{ .string = s }, scratch);
        }
        return false;
    }

    /// Structural equality of the JSON form (as `JSON.stringify(a) === JSON.stringify(b)`,
    /// ignoring key order inside objects only when `ordered` is false).
    pub fn deepEquals(a: Value, b: Value) bool {
        const ta = std.meta.activeTag(a);
        if (ta != std.meta.activeTag(b)) return false;
        return switch (a) {
            .array => |xs| xs.len == b.array.len and for (xs, b.array) |x, y| {
                if (!deepEquals(x, y)) break false;
            } else true,
            .object => |xs| xs.len == b.object.len and for (xs) |f| {
                const other = b.get(f.key) orelse break false;
                if (!deepEquals(f.value, other)) break false;
            } else true,
            .number => |x| x == b.number or (std.math.isNan(x) and std.math.isNan(b.number)),
            else => identical(a, b),
        };
    }

    // ─── JSON ───────────────────────────────────────────────────────────────

    /// Converts parsed JSON into a value. Strings and keys are borrowed from `json`.
    pub fn fromJson(arena: Allocator, json: std.json.Value) Allocator.Error!Value {
        return switch (json) {
            .null => .null,
            .bool => |b| .{ .boolean = b },
            .integer => |i| .{ .number = @floatFromInt(i) },
            .float => |f| .{ .number = f },
            .number_string => |s| .{ .number = std.fmt.parseFloat(f64, s) catch 0 },
            .string => |s| .{ .string = s },
            .array => |items| blk: {
                const out = try arena.alloc(Value, items.items.len);
                for (items.items, out) |item, *o| o.* = try fromJson(arena, item);
                break :blk .{ .array = out };
            },
            .object => |map| blk: {
                const out = try arena.alloc(Field, map.count());
                var it = map.iterator();
                var i: usize = 0;
                while (it.next()) |entry| : (i += 1) {
                    out[i] = .{ .key = entry.key_ptr.*, .value = try fromJson(arena, entry.value_ptr.*) };
                }
                break :blk .{ .object = out };
            },
        };
    }

    /// Writes the JSON form. Non-data values write as their summary shapes:
    /// an element as `{type, props}`, a plan as `{actions}`, a binding as `{$binding}`.
    pub fn writeJson(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (v) {
            .null, .expr => try w.writeAll("null"),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .number => |x| if (std.math.isNan(x) or std.math.isInf(x))
                try w.writeAll("null")
            else
                try ecma.formatNumber(w, x),
            .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
            .array => |items| {
                try w.writeByte('[');
                for (items, 0..) |item, i| {
                    if (i > 0) try w.writeByte(',');
                    try item.writeJson(w);
                }
                try w.writeByte(']');
            },
            .object => |fields| try writeFields(fields, w, false),
            .element => |e| {
                try w.writeAll("{\"type\":");
                try std.json.Stringify.encodeJsonString(e.type_name, .{}, w);
                try w.writeAll(",\"props\":");
                try writeFields(e.props, w, true);
                try w.writeByte('}');
            },
            .plan => |p| try writePlan(p, w),
            .binding => |b| {
                try w.writeAll("{\"$binding\":");
                try std.json.Stringify.encodeJsonString(b.target, .{}, w);
                try w.writeByte('}');
            },
        }
    }

    fn writeFields(fields: []const Field, w: *std.Io.Writer, skip_null: bool) std.Io.Writer.Error!void {
        try w.writeByte('{');
        var first = true;
        for (fields) |f| {
            if (skip_null and (f.value == .null or f.value == .expr)) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try std.json.Stringify.encodeJsonString(f.key, .{}, w);
            try w.writeByte(':');
            try f.value.writeJson(w);
        }
        try w.writeByte('}');
    }

    fn writePlan(p: *const ActionPlan, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"actions\":[");
        for (p.steps, 0..) |s, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"action\":");
            switch (s) {
                .run => |r| {
                    try w.writeAll("\"Run\",\"args\":[");
                    try std.json.Stringify.encodeJsonString(r.statement_id, .{}, w);
                },
                .to_assistant => |t| {
                    try w.writeAll("\"ToAssistant\",\"args\":[");
                    try std.json.Stringify.encodeJsonString(t.message, .{}, w);
                    if (t.context) |c| if (c != .null) {
                        try w.writeByte(',');
                        try c.writeJson(w);
                    };
                },
                .open_url => |o| {
                    try w.writeAll("\"OpenUrl\",\"args\":[");
                    try std.json.Stringify.encodeJsonString(o.url, .{}, w);
                },
                .set => |st| {
                    try w.writeAll("\"Set\",\"args\":[");
                    try std.json.Stringify.encodeJsonString(st.target, .{}, w);
                },
                .reset => |r| {
                    try w.writeAll("\"Reset\",\"args\":[");
                    for (r.targets, 0..) |t, j| {
                        if (j > 0) try w.writeByte(',');
                        try std.json.Stringify.encodeJsonString(t, .{}, w);
                    }
                },
                .custom => |c| {
                    try std.json.Stringify.encodeJsonString(c.name, .{}, w);
                    try w.writeAll(",\"args\":[");
                    for (c.params, 0..) |f, j| {
                        if (j > 0) try w.writeByte(',');
                        try f.value.writeJson(w);
                    }
                },
            }
            try w.writeAll("]}");
        }
        try w.writeAll("]}");
    }

    /// The JSON form as a string, allocated in `arena`.
    pub fn toJson(v: Value, arena: Allocator) Allocator.Error![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        v.writeJson(&aw.writer) catch return error.OutOfMemory;
        return aw.written();
    }

    /// Deep-copies data into `gpa`-owned memory; free it with `deinit`. Elements, plans,
    /// bindings, and expressions are copied as references and must outlive the copy.
    pub fn clone(v: Value, gpa: Allocator) Allocator.Error!Value {
        return switch (v) {
            .string => |s| .{ .string = try gpa.dupe(u8, s) },
            .array => |items| blk: {
                const out = try gpa.alloc(Value, items.len);
                for (items, out) |item, *o| o.* = try item.clone(gpa);
                break :blk .{ .array = out };
            },
            .object => |fields| blk: {
                const out = try gpa.alloc(Field, fields.len);
                for (fields, out) |f, *o| o.* = .{ .key = try gpa.dupe(u8, f.key), .value = try f.value.clone(gpa) };
                break :blk .{ .object = out };
            },
            else => v,
        };
    }

    /// Frees a value made by `clone`.
    pub fn deinit(v: Value, gpa: Allocator) void {
        switch (v) {
            .string => |s| gpa.free(s),
            .array => |items| {
                for (items) |item| item.deinit(gpa);
                gpa.free(items);
            },
            .object => |fields| {
                for (fields) |f| {
                    gpa.free(f.key);
                    f.value.deinit(gpa);
                }
                gpa.free(fields);
            },
            else => {},
        }
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "coercion follows the spec" {
    try testing.expectEqual(@as(f64, 10), (Value{ .string = "5" }).toNumber() * 2);
    try testing.expectEqual(@as(f64, 0), (Value{ .string = "abc" }).toNumber());
    try testing.expectEqual(@as(f64, 1), (Value{ .boolean = true }).toNumber());
    try testing.expectEqual(@as(f64, 0), (@as(Value, .null)).toNumber());
    try testing.expect(!(Value{ .string = "" }).truthy());
    try testing.expect((Value{ .array = &.{} }).truthy());
    try testing.expect(!(Value{ .number = std.math.nan(f64) }).truthy());
}

test "loose equality follows IsLooselyEqual" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((Value{ .number = 5 }).looseEquals(.{ .string = "5" }, a));
    try testing.expect((Value{ .string = "" }).looseEquals(.{ .number = 0 }, a));
    try testing.expect(!(@as(Value, .null)).looseEquals(.{ .number = 0 }, a));
    try testing.expect((Value{ .boolean = true }).looseEquals(.{ .string = "1" }, a));
    const arr = [_]Value{ .{ .number = 1 }, .{ .number = 2 } };
    try testing.expect((Value{ .array = &arr }).looseEquals(.{ .string = "1,2" }, a));
}

test "String() and JSON forms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const arr = [_]Value{ .{ .number = 1 }, .null, .{ .string = "x" } };
    try testing.expectEqualStrings("1,,x", try (Value{ .array = &arr }).toString(a));
    try testing.expectEqualStrings("[1,null,\"x\"]", try (Value{ .array = &arr }).toJson(a));
    const fields = [_]Field{ .{ .key = "a", .value = .{ .number = 0.5 } }, .{ .key = "b", .value = .null } };
    try testing.expectEqualStrings("{\"a\":0.5,\"b\":null}", try (Value{ .object = &fields }).toJson(a));
}

test "clone and deinit round trip" {
    const fields = [_]Field{.{ .key = "k", .value = .{ .string = "v" } }};
    const items = [_]Value{ .{ .object = &fields }, .{ .number = 3 } };
    const copy = try (Value{ .array = &items }).clone(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expect(copy.deepEquals(.{ .array = &items }));
}
