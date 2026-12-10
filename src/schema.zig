//! Validation of materialized values against JSON Schema fragments (language.md,
//! sections 8.2 and 8.4).
//!
//! Every violation is reported, then one rule applies at each edge: a schema default
//! replaces the invalid value; an invalid required value makes its parent invalid; an
//! invalid optional value is removed. Array items are always removed. Validation never
//! mutates: it returns the value itself, a cleaned copy, or `null` for invalid.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const errors = @import("errors.zig");
const library = @import("library.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Field = value_mod.Field;
const Library = library.Library;

/// What validation found wrong, with the parts each message needs.
pub const Issue = union(enum) {
    type_mismatch: struct { expected: []const u8, actual: []const u8 },
    missing_required: ?[]const u8,
    null_required: ?[]const u8,
    unknown_component: ?[]const u8,
    inline_reserved,
    excess_args: struct { declared: usize, got: usize },
    unknown_function,
    query_cycle: []const u8,
    no_root: enum { missing, not_component, fallback },
};

/// Collects issues with the statement they belong to.
pub const Reporter = struct {
    arena: Allocator,
    list: *std.ArrayList(errors.Error),
    lib: ?*const Library = null,
    statement_id: ?[]const u8 = null,
    /// The input needed implicit closing: checks that more text could fix wait.
    partial: bool = false,

    pub fn report(r: *Reporter, component: []const u8, path: []const u8, issue: Issue) Allocator.Error!void {
        const a = r.arena;
        var hint: ?[]const u8 = null;
        const message: []const u8 = switch (issue) {
            .type_mismatch => |t| try std.fmt.allocPrint(a, "field \"{s}\" expects {s} but got {s}", .{ path, t.expected, t.actual }),
            .missing_required => |sig| blk: {
                hint = sig;
                break :blk if (sig) |s|
                    try std.fmt.allocPrint(a, "missing required field \"{s}\" — signature: {s}", .{ path, s })
                else
                    try std.fmt.allocPrint(a, "missing required field \"{s}\"", .{path});
            },
            .null_required => |sig| blk: {
                hint = sig;
                break :blk if (sig) |s|
                    try std.fmt.allocPrint(a, "required field \"{s}\" cannot be null — signature: {s}", .{ path, s })
                else
                    try std.fmt.allocPrint(a, "required field \"{s}\" cannot be null", .{path});
            },
            .unknown_component => |available| blk: {
                if (available) |list| hint = try std.fmt.allocPrint(a, "Available components: {s}", .{list});
                break :blk if (available) |list|
                    try std.fmt.allocPrint(a, "Unknown component \"{s}\" — not found in catalog or builtins. Available components: {s}", .{ component, list })
                else
                    try std.fmt.allocPrint(a, "Unknown component \"{s}\" — not found in catalog or builtins", .{component});
            },
            .inline_reserved => try std.fmt.allocPrint(a, "{s}() must be declared as a top-level statement, not used inline as a value", .{component}),
            .excess_args => |x| try std.fmt.allocPrint(a, "{s} takes {d} arg(s), got {d} ({d} excess dropped)", .{ component, x.declared, x.got, x.got - x.declared }),
            .unknown_function => try std.fmt.allocPrint(a, "Unknown function \"@{s}\": not a built-in or action step. The call evaluates to null", .{component}),
            .query_cycle => |cycle| try std.fmt.allocPrint(a, "Queries {s} read each other's results, so none of them can run first. They do not run", .{cycle}),
            .no_root => |reason| switch (reason) {
                .not_component => "root does not evaluate to a component",
                .fallback => try std.fmt.allocPrint(a, "No root statement. Rendering the first statement that calls the root component {s}", .{component}),
                .missing => if (component.len > 0)
                    try std.fmt.allocPrint(a, "No root statement, and no statement calls the root component {s}", .{component})
                else
                    "No root statement",
            },
        };
        const code: errors.Code = switch (issue) {
            .type_mismatch => .type_mismatch,
            .missing_required => .missing_required,
            .null_required => .null_required,
            .unknown_component => .unknown_component,
            .inline_reserved => .inline_reserved,
            .excess_args => .excess_args,
            .unknown_function => .unknown_function,
            .query_cycle => .query_cycle,
            .no_root => .no_root,
        };
        try r.list.append(a, .{
            .code = code,
            .message = message,
            .statement_id = r.statement_id,
            .component = component,
            .path = path,
            .hint = hint,
            .warning = issue == .no_root and issue.no_root == .fallback,
        });
    }
};

fn isComposite(s: json.Value) bool {
    const o = s.object;
    return o.contains("$ref") or o.contains("anyOf") or o.contains("oneOf") or o.contains("allOf");
}

fn jsType(v: Value) []const u8 {
    return switch (v) {
        .array => "array",
        .string => "string",
        .number => "number",
        .boolean => "boolean",
        else => "object",
    };
}

/// The `$ref` names of a slot: one for `$ref`, several for `anyOf` or `oneOf`.
fn slotRefNames(a: Allocator, s: json.Value) Allocator.Error![]const ?[]const u8 {
    const options: []const json.Value = if (s.object.get("anyOf")) |x|
        (if (x == .array) x.array.items else &.{})
    else if (s.object.get("oneOf")) |x|
        (if (x == .array) x.array.items else &.{})
    else
        &.{s};
    const out = try a.alloc(?[]const u8, options.len);
    for (options, out) |o, *n| n.* = library.refName(o);
    return out;
}

fn isOnlyComponentSlot(r: *Reporter, s: json.Value) Allocator.Error!bool {
    const lib = r.lib orelse return false;
    const names = try slotRefNames(r.arena, s);
    if (names.len == 0) return false;
    for (names) |n| {
        const name = n orelse return false;
        if (lib.component(name) == null) return false;
    }
    return true;
}

/// `SameValueZero` between a schema literal and a value, as `Array.prototype.includes`.
fn literalMatches(lit: json.Value, v: Value) bool {
    return switch (lit) {
        .string => |s| v == .string and std.mem.eql(u8, s, v.string),
        .bool => |b| v == .boolean and v.boolean == b,
        .integer => |i| v == .number and v.number == @as(f64, @floatFromInt(i)),
        .float => |f| v == .number and v.number == f,
        .null => v == .null,
        else => false,
    };
}

/// Checks a scalar or enum leaf. Returns true when it reported a mismatch.
fn checkLeaf(r: *Reporter, v: Value, s: json.Value, component: []const u8, path: []const u8) Allocator.Error!bool {
    const enum_values: ?[]const json.Value = if (s.object.get("enum")) |e|
        (if (e == .array) e.array.items else null)
    else if (s.object.get("const")) |c|
        try r.arena.dupe(json.Value, &.{c})
    else
        null;
    if (enum_values) |lits| {
        // Enum membership waits for the stream to end: a partial literal may still grow.
        if (r.partial) return false;
        if (!(v == .string or v == .number or v == .boolean)) return false;
        for (lits) |lit| if (literalMatches(lit, v)) return false;
        try r.report(component, path, .{ .type_mismatch = .{
            .expected = try std.fmt.allocPrint(r.arena, "one of [{s}]", .{try library.joinLiterals(r.arena, lits, ", ")}),
            .actual = try v.toJson(r.arena),
        } });
        return true;
    }
    const t = library.stringField(s, "type") orelse return false;
    const expected: []const u8 = if (std.mem.eql(u8, t, "integer")) "number" else t;
    if (!(std.mem.eql(u8, expected, "string") or std.mem.eql(u8, expected, "number") or std.mem.eql(u8, expected, "boolean"))) return false;
    const actual = jsType(v);
    if (std.mem.eql(u8, expected, actual)) return false;
    try r.report(component, path, .{ .type_mismatch = .{ .expected = expected, .actual = actual } });
    return true;
}

/// A default from the schema, as a value.
pub fn defaultValue(a: Allocator, schema: ?json.Value) Allocator.Error!?Value {
    const d = library.schemaDefault(schema) orelse return null;
    return try Value.fromJson(a, d);
}

/// The edge rule for an invalid value: its default, else `.invalid` when required, else
/// `.omit`.
pub const Resolution = union(enum) { value: Value, invalid, omit };

pub fn resolveInvalid(a: Allocator, required: bool, schema: ?json.Value) Allocator.Error!Resolution {
    if (try defaultValue(a, schema)) |d| return .{ .value = d };
    return if (required) .invalid else .omit;
}

fn validateObject(r: *Reporter, v: Value, s: json.Value, component: []const u8, path: []const u8) Allocator.Error!?Value {
    const fields: []const Field = switch (v) {
        .object => |f| f,
        .plan, .binding => return v,
        else => {
            try r.report(component, path, .{ .type_mismatch = .{ .expected = "object", .actual = jsType(v) } });
            return null;
        },
    };
    const props: ?json.Value = library.objectField(s, "properties");
    const required: []const json.Value = if (s.object.get("required")) |x| (if (x == .array) x.array.items else &.{}) else &.{};
    var out: ?std.ArrayList(Field) = null;
    var invalid = false;

    const ensureCopy = struct {
        fn f(a: Allocator, o: *?std.ArrayList(Field), src: []const Field) Allocator.Error!*std.ArrayList(Field) {
            if (o.* == null) {
                var list: std.ArrayList(Field) = .empty;
                try list.appendSlice(a, src);
                o.* = list;
            }
            return &o.*.?;
        }
    }.f;

    // Required keys are a structural check: only on complete input.
    if (!r.partial) {
        for (required) |req| {
            if (req != .string) continue;
            const key = req.string;
            const present = (Value{ .object = fields }).get(key);
            if (present != null and present.? != .null) continue;
            const sub = if (props) |p| p.object.get(key) else null;
            if (try defaultValue(r.arena, sub)) |d| {
                const list = try ensureCopy(r.arena, &out, fields);
                setField(list, r.arena, key, d) catch return error.OutOfMemory;
                continue;
            }
            const sub_path = try std.fmt.allocPrint(r.arena, "{s}/{s}", .{ path, key });
            try r.report(component, sub_path, if (present != null) .{ .null_required = null } else .{ .missing_required = null });
            invalid = true;
        }
    }
    if (props) |p| {
        var it = p.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const current = (Value{ .object = if (out) |o| o.items else fields }).get(key) orelse continue;
            const sub_path = try std.fmt.allocPrint(r.arena, "{s}/{s}", .{ path, key });
            const checked = try validate(r, current, entry.value_ptr.*, component, sub_path);
            var next: Resolution = if (checked) |c| .{ .value = c } else blk: {
                var is_required = false;
                for (required) |req| {
                    if (req == .string and std.mem.eql(u8, req.string, key)) is_required = true;
                }
                break :blk try resolveInvalid(r.arena, is_required, entry.value_ptr.*);
            };
            switch (next) {
                .invalid => {
                    invalid = true;
                    continue;
                },
                .value => |nv| if (nv.identical(current)) continue,
                .omit => {},
            }
            const list = try ensureCopy(r.arena, &out, fields);
            switch (next) {
                .value => |nv| setField(list, r.arena, key, nv) catch return error.OutOfMemory,
                .omit => removeField(list, key),
                .invalid => unreachable,
            }
            next = .omit;
        }
    }
    if (invalid) return null;
    return if (out) |o| .{ .object = o.items } else v;
}

fn setField(list: *std.ArrayList(Field), a: Allocator, key: []const u8, v: Value) Allocator.Error!void {
    for (list.items) |*f| if (std.mem.eql(u8, f.key, key)) {
        f.value = v;
        return;
    };
    try list.append(a, .{ .key = key, .value = v });
}

fn removeField(list: *std.ArrayList(Field), key: []const u8) void {
    for (list.items, 0..) |f, i| if (std.mem.eql(u8, f.key, key)) {
        _ = list.orderedRemove(i);
        return;
    };
}

fn validateArray(r: *Reporter, v: Value, s: json.Value, component: []const u8, path: []const u8) Allocator.Error!?Value {
    if (v != .array) {
        try r.report(component, path, .{ .type_mismatch = .{ .expected = "array", .actual = jsType(v) } });
        return null;
    }
    const items_schema = s.object.get("items") orelse return v;
    if (items_schema != .object) return v;
    const items = v.array;
    var out: ?std.ArrayList(Value) = null;
    for (items, 0..) |item, i| {
        const item_path = try std.fmt.allocPrint(r.arena, "{s}/{d}", .{ path, i });
        const next = try validate(r, item, items_schema, component, item_path);
        const changed = if (next) |n| !n.identical(item) else true;
        if (changed and out == null) {
            out = .empty;
            try out.?.appendSlice(r.arena, items[0..i]);
        }
        if (out) |*o| if (next) |n| try o.append(r.arena, n);
    }
    return if (out) |o| .{ .array = o.items } else v;
}

/// Validates a materialized value against a schema fragment. Returns the value (or a
/// cleaned copy), or null when it is invalid (after reporting why).
pub fn validate(r: *Reporter, v: Value, schema: ?json.Value, component: []const u8, path: []const u8) Allocator.Error!?Value {
    const s = schema orelse return v;
    if (s != .object) return v;
    switch (v) {
        // Absence and null are handled by the parent's required checks.
        .null => return v,
        // Runtime expressions resolve later.
        .expr => return v,
        // A child component: only its position is checked here.
        .element => |e| {
            if (isComposite(s)) return v;
            const has_type = library.stringField(s, "type") != null;
            if (has_type or s.object.contains("enum") or s.object.contains("const")) {
                try r.report(component, path, .{ .type_mismatch = .{
                    .expected = library.stringField(s, "type") orelse "a literal value",
                    .actual = try std.fmt.allocPrint(r.arena, "component \"{s}\"", .{e.type_name}),
                } });
                return null;
            }
            return v;
        },
        else => {},
    }
    if (isComposite(s)) {
        // Data (an object, array, string, number or boolean) in a component-only slot.
        if (!try isOnlyComponentSlot(r, s)) return v;
        const names = try slotRefNames(r.arena, s);
        var expected: std.ArrayList(u8) = .empty;
        for (names, 0..) |n, i| {
            if (i > 0) try expected.appendSlice(r.arena, " | ");
            try expected.appendSlice(r.arena, n orelse "");
        }
        try r.report(component, path, .{ .type_mismatch = .{
            .expected = expected.items,
            .actual = switch (v) {
                .array => "array",
                .object => "plain object",
                else => jsType(v),
            },
        } });
        return null;
    }
    const t = library.stringField(s, "type") orelse "";
    if (std.mem.eql(u8, t, "object")) return validateObject(r, v, s, component, path);
    if (std.mem.eql(u8, t, "array")) return validateArray(r, v, s, component, path);
    return if (try checkLeaf(r, v, s, component, path)) null else v;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

fn schemaOf(a: Allocator, text: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, a, text, .{});
}

test "scalar and enum checks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(errors.Error) = .empty;
    var r: Reporter = .{ .arena = a, .list = &list };
    const color = try schemaOf(a, "{\"type\":\"string\",\"enum\":[\"gray\",\"green\"]}");
    try testing.expect((try validate(&r, .{ .string = "green" }, color, "Tag", "/color")) != null);
    try testing.expect((try validate(&r, .{ .string = "purple" }, color, "Tag", "/color")) == null);
    try testing.expectEqual(errors.Code.type_mismatch, list.items[0].code);
    // Enum checks wait while streaming.
    r.partial = true;
    try testing.expect((try validate(&r, .{ .string = "gre" }, color, "Tag", "/color")) != null);
    const num = try schemaOf(a, "{\"type\":\"number\"}");
    try testing.expect((try validate(&r, .{ .string = "5" }, num, "Metric", "/value")) == null);
}

test "array items are pruned, objects fill defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(errors.Error) = .empty;
    var r: Reporter = .{ .arena = a, .list = &list };
    const nums = try schemaOf(a, "{\"type\":\"array\",\"items\":{\"type\":\"number\"}}");
    const items = [_]Value{ .{ .number = 1 }, .{ .string = "x" }, .{ .number = 3 } };
    const out = (try validate(&r, .{ .array = &items }, nums, "C", "/data")).?;
    try testing.expectEqual(@as(usize, 2), out.array.len);
    const obj = try schemaOf(a, "{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\",\"default\":\"d\"}},\"required\":[\"k\"]}");
    const filled = (try validate(&r, .{ .object = &.{} }, obj, "C", "/o")).?;
    try testing.expectEqualStrings("d", filled.get("k").?.string);
}
