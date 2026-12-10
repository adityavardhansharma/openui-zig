//! A component library, read from a LibrarySpec (prompt.md, section 2).
//!
//! The schema is the single source of truth for arguments: the key order of each
//! component's `properties` is its positional order, `required` lists the required
//! props, and `$ref`s name components or actions. Binding props are the one fact only the
//! signature carries (`$binding<type>`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const builtins = @import("builtins.zig");
const Value = @import("value.zig").Value;
const Field = @import("value.zig").Field;

pub const ParamDef = struct {
    name: []const u8,
    required: bool,
    /// The schema's `default`, used when the argument is missing or invalid.
    default: ?json.Value = null,
    /// The prop's JSON Schema, with data `$ref`s inlined.
    schema: ?json.Value = null,
};

pub const CallKind = enum { function, action };

/// A `@Name(...)` call target: a built-in, a library function, or a library action.
pub const CallDef = struct {
    kind: CallKind,
    params: []const ParamDef,
    /// Built-ins coerce their arguments and skip validation.
    builtin: bool = false,
    /// Lazy calls read their arguments unevaluated (`@Each`, `@Run`, `@Set`, `@Reset`, `Action`).
    lazy: bool = false,
};

pub const Component = struct {
    name: []const u8,
    params: []const ParamDef,
    /// Props whose signature prints `$binding<type>`.
    bindable: []const []const u8 = &.{},
    description: []const u8 = "",
    signature: []const u8 = "",

    pub fn isBindable(c: *const Component, prop: []const u8) bool {
        for (c.bindable) |b| if (std.mem.eql(u8, b, prop)) return true;
        return false;
    }

    pub fn param(c: *const Component, name: []const u8) ?*const ParamDef {
        for (c.params) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
};

/// A host implementation of a library function. Functions are pure and synchronous:
/// they read `args` (keyed by the function's param names) and return a value allocated in
/// `arena`. An error is reported as `runtime-error` and the call evaluates to null.
pub const FunctionImpl = struct {
    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, arena: Allocator, args: []const Field) anyerror!Value,
};

pub const Function = struct {
    name: []const u8,
    description: []const u8 = "",
    /// The `params` object schema.
    params_schema: json.Value,
    returns: ?json.Value = null,
    impl: ?FunctionImpl = null,
};

pub const Action = struct {
    name: []const u8,
    description: []const u8 = "",
    params_schema: json.Value,
};

pub const Library = struct {
    arena_state: std.heap.ArenaAllocator,
    id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    /// The root component, used to find the entry when there is no `root` statement.
    root: ?[]const u8 = null,
    components: std.StringArrayHashMapUnmanaged(Component) = .empty,
    /// Built-ins first, then the library's functions and actions.
    calls: std.StringArrayHashMapUnmanaged(CallDef) = .empty,
    functions: std.StringArrayHashMapUnmanaged(Function) = .empty,
    actions: std.StringArrayHashMapUnmanaged(Action) = .empty,
    /// The full LibrarySpec document, for prompt generation and tooling.
    spec: json.Value = .null,

    pub fn arena(lib: *Library) Allocator {
        return lib.arena_state.allocator();
    }

    pub fn deinit(lib: *Library) void {
        lib.arena_state.deinit();
        lib.* = undefined;
    }

    pub fn component(lib: *const Library, name: []const u8) ?*const Component {
        return lib.components.getPtr(name);
    }

    pub fn call(lib: *const Library, name: []const u8) ?CallDef {
        return lib.calls.get(name);
    }

    /// Registers the implementation of a library function declared in the spec.
    pub fn setFunction(lib: *Library, name: []const u8, impl: FunctionImpl) error{UnknownFunction}!void {
        const f = lib.functions.getPtr(name) orelse return error.UnknownFunction;
        f.impl = impl;
    }

    /// Reads a LibrarySpec document (prompt.md, section 2). The text is copied.
    pub fn fromSpecJson(gpa: Allocator, text: []const u8) !Library {
        var lib: Library = .{ .arena_state = .init(gpa) };
        errdefer lib.arena_state.deinit();
        const a = lib.arena();
        const doc = try json.parseFromSliceLeaky(json.Value, a, try a.dupe(u8, text), .{});
        if (doc != .object) return error.InvalidLibrarySpec;
        try lib.load(doc);
        return lib;
    }

    /// Builds a library from an already-parsed LibrarySpec value whose memory outlives it.
    pub fn fromSpec(gpa: Allocator, doc: json.Value) !Library {
        var lib: Library = .{ .arena_state = .init(gpa) };
        errdefer lib.arena_state.deinit();
        if (doc != .object) return error.InvalidLibrarySpec;
        try lib.load(doc);
        return lib;
    }

    fn load(lib: *Library, doc: json.Value) !void {
        const a = lib.arena();
        lib.spec = doc;
        lib.id = stringField(doc, "id");
        lib.version = stringField(doc, "version");
        lib.root = stringField(doc, "root");
        const schema = objectField(doc, "schema") orelse return error.InvalidLibrarySpec;
        try lib.compileSchema(schema);

        // Bindable props and display text come from the derived `components` entries.
        if (objectField(doc, "components")) |entries| {
            var it = entries.object.iterator();
            while (it.next()) |entry| {
                const c = lib.components.getPtr(entry.key_ptr.*) orelse continue;
                const sig = stringField(entry.value_ptr.*, "signature") orelse "";
                c.signature = sig;
                c.description = stringField(entry.value_ptr.*, "description") orelse c.description;
                c.bindable = try bindablePropsOf(a, sig);
            }
        }
    }

    /// Compiles the validation schema: components and their params, data `$defs`, and
    /// the call registry.
    fn compileSchema(lib: *Library, schema: json.Value) !void {
        const a = lib.arena();
        const defs_obj = objectField(schema, "$defs");
        const props_obj = objectField(schema, "properties");
        const functions_obj = objectField(schema, "functions");
        const actions_obj = objectField(schema, "actions");

        // Action `$defs` and named prop types are data shapes, never components.
        var data_defs: std.StringHashMapUnmanaged(json.Value) = .empty;
        if (defs_obj) |defs| {
            var it = defs.object.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                if (isGeneratedSchemaName(name)) continue;
                const is_data = if (props_obj) |p|
                    !p.object.contains(name)
                else
                    isActionName(name, actions_obj);
                if (is_data) try data_defs.put(a, try std.fmt.allocPrint(a, "#/$defs/{s}", .{name}), entry.value_ptr.*);
            }
            it = defs.object.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                if (isGeneratedSchemaName(name)) continue;
                const is_component = if (props_obj) |p|
                    p.object.contains(name)
                else
                    !data_defs.contains(try std.fmt.allocPrint(a, "#/$defs/{s}", .{name}));
                if (!is_component) continue;
                try lib.components.put(a, name, .{
                    .name = name,
                    .params = try compileParams(a, entry.value_ptr.*, &data_defs),
                    .description = stringField(entry.value_ptr.*, "description") orelse "",
                });
            }
        }

        // The call registry: the built-ins, then the library's functions and actions.
        for (std.enums.values(builtins.Function)) |fun| {
            try lib.calls.put(a, @tagName(fun), .{
                .kind = .function,
                .params = try builtinParams(a, fun.params()),
                .builtin = true,
                .lazy = fun == .Each,
            });
        }
        for (std.enums.values(builtins.Step)) |st| {
            try lib.calls.put(a, @tagName(st), .{
                .kind = .action,
                .params = try builtinParams(a, st.params()),
                .builtin = true,
                .lazy = st == .Run or st == .Set or st == .Reset,
            });
        }
        try lib.calls.put(a, "Action", .{
            .kind = .action,
            .params = try a.dupe(ParamDef, &.{.{ .name = "steps", .required = true }}),
            .builtin = true,
            .lazy = true,
        });

        if (functions_obj) |fns| {
            var it = fns.object.iterator();
            while (it.next()) |entry| {
                const params_schema = objectField(entry.value_ptr.*, "params") orelse emptyObject();
                try lib.calls.put(a, entry.key_ptr.*, .{
                    .kind = .function,
                    .params = try compileParams(a, params_schema, &data_defs),
                });
                try lib.functions.put(a, entry.key_ptr.*, .{
                    .name = entry.key_ptr.*,
                    .description = stringField(entry.value_ptr.*, "description") orelse "",
                    .params_schema = try inlineDataRefs(a, params_schema, &data_defs, &.{}),
                    .returns = if (entry.value_ptr.*.object.get("returns")) |r| try inlineDataRefs(a, r, &data_defs, &.{}) else null,
                });
            }
        }
        if (actions_obj) |acts| {
            var it = acts.object.iterator();
            while (it.next()) |entry| {
                const params_schema = objectField(entry.value_ptr.*, "params") orelse emptyObject();
                try lib.calls.put(a, entry.key_ptr.*, .{
                    .kind = .action,
                    .params = try compileParams(a, params_schema, &data_defs),
                });
                try lib.actions.put(a, entry.key_ptr.*, .{
                    .name = entry.key_ptr.*,
                    .description = stringField(entry.value_ptr.*, "description") orelse "",
                    .params_schema = try inlineDataRefs(a, params_schema, &data_defs, &.{}),
                });
            }
        }
    }
};

fn emptyObject() json.Value {
    return .{ .object = .empty };
}

/// zod names an untagged recursive type `__schema0`; it is skipped, as in the reference.
fn isGeneratedSchemaName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, "__schema")) return false;
    const rest = name["__schema".len..];
    if (rest.len == 0) return false;
    for (rest) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Action names: the built-in action `$defs` plus the library's custom actions.
fn isActionName(name: []const u8, actions_obj: ?json.Value) bool {
    if (std.mem.eql(u8, name, "ActionExpression") or std.mem.eql(u8, name, "OpenUrl") or std.mem.eql(u8, name, "ToAssistant")) return true;
    if (actions_obj) |acts| return acts.object.contains(name);
    return false;
}

fn builtinParams(a: Allocator, names: []const []const u8) Allocator.Error![]const ParamDef {
    const out = try a.alloc(ParamDef, names.len);
    for (names, out) |n, *p| p.* = .{ .name = n, .required = false };
    return out;
}

pub fn stringField(v: json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

pub fn objectField(v: json.Value, key: []const u8) ?json.Value {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .object) f else null;
}

/// The `default` of a schema fragment, if it has one.
pub fn schemaDefault(schema: ?json.Value) ?json.Value {
    const s = schema orelse return null;
    if (s != .object) return null;
    return s.object.get("default");
}

fn compileParams(a: Allocator, def: json.Value, data_defs: *const std.StringHashMapUnmanaged(json.Value)) ![]const ParamDef {
    const properties = objectField(def, "properties") orelse return &.{};
    var required: []const json.Value = &.{};
    if (def.object.get("required")) |r| if (r == .array) {
        required = r.array.items;
    };
    const out = try a.alloc(ParamDef, properties.object.count());
    var it = properties.object.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        const schema = if (data_defs.count() > 0)
            try inlineDataRefs(a, entry.value_ptr.*, data_defs, &.{})
        else
            entry.value_ptr.*;
        var is_required = false;
        for (required) |r| {
            if (r == .string and std.mem.eql(u8, r.string, entry.key_ptr.*)) is_required = true;
        }
        out[i] = .{
            .name = entry.key_ptr.*,
            .required = is_required,
            .default = schemaDefault(schema),
            .schema = schema,
        };
    }
    return out;
}

/// Replaces `{ "$ref": "#/$defs/Data" }` with that def's body plus the keys beside the
/// `$ref`, so action slots and named prop types validate as inline schemas. A def that
/// refers to itself stays a `$ref` inside its own body, so inlining ends.
fn inlineDataRefs(
    a: Allocator,
    node: json.Value,
    defs: *const std.StringHashMapUnmanaged(json.Value),
    inlining: []const []const u8,
) Allocator.Error!json.Value {
    switch (node) {
        .object => |obj| {
            if (obj.get("$ref")) |ref| if (ref == .string) {
                const body = defs.get(ref.string) orelse return node;
                for (inlining) |seen| if (std.mem.eql(u8, seen, ref.string)) return node;
                const next = try a.alloc([]const u8, inlining.len + 1);
                @memcpy(next[0..inlining.len], inlining);
                next[inlining.len] = ref.string;
                const inlined = try inlineDataRefs(a, body, defs, next);
                var merged: json.ObjectMap = .empty;
                if (inlined == .object) {
                    var it = inlined.object.iterator();
                    while (it.next()) |e| try merged.put(a, e.key_ptr.*, e.value_ptr.*);
                }
                var it = obj.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, "$ref")) continue;
                    try merged.put(a, e.key_ptr.*, e.value_ptr.*);
                }
                return .{ .object = merged };
            };
            var copy: json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |e| try copy.put(a, e.key_ptr.*, try inlineDataRefs(a, e.value_ptr.*, defs, inlining));
            return .{ .object = copy };
        },
        .array => |arr| {
            var copy: json.Array = .init(a);
            for (arr.items) |item| try copy.append(try inlineDataRefs(a, item, defs, inlining));
            return .{ .array = copy };
        },
        else => return node,
    }
}

/// Prop names printed `name: $binding<...>` or `name?: $binding<...>` in a signature.
fn bindablePropsOf(a: Allocator, signature: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, signature, i, ": $binding<")) |at| {
        var name_end = at;
        if (name_end > 0 and signature[name_end - 1] == '?') name_end -= 1;
        var name_start = name_end;
        while (name_start > 0 and (std.ascii.isAlphanumeric(signature[name_start - 1]) or signature[name_start - 1] == '_')) name_start -= 1;
        if (name_start < name_end) try out.append(a, signature[name_start..name_end]);
        i = at + 1;
    }
    return out.items;
}

/// The schema `$ref` name: `{ "$ref": "#/$defs/Card" }` is `Card`.
pub fn refName(schema: json.Value) ?[]const u8 {
    const ref = stringField(schema, "$ref") orelse return null;
    const slash = std.mem.lastIndexOfScalar(u8, ref, '/') orelse return ref;
    return ref[slash + 1 ..];
}

/// A short type for hints: a `$ref` name, enum literals, or the scalar type.
pub fn typeHint(a: Allocator, schema: ?json.Value) Allocator.Error!?[]const u8 {
    const s = schema orelse return null;
    if (s != .object) return null;
    if (refName(s)) |r| return r;
    if (s.object.get("enum")) |e| if (e == .array) return try joinLiterals(a, e.array.items, "|");
    if (s.object.get("const")) |c| return try joinLiterals(a, &.{c}, "|");
    if (stringField(s, "type")) |t| return if (std.mem.eql(u8, t, "integer")) "number" else t;
    return null;
}

pub fn joinLiterals(a: Allocator, items: []const json.Value, sep: []const u8) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    for (items, 0..) |item, i| {
        if (i > 0) aw.writer.writeAll(sep) catch return error.OutOfMemory;
        json.Stringify.value(item, .{}, &aw.writer) catch return error.OutOfMemory;
    }
    return aw.written();
}

/// `Header(title*: string, variant: "a"|"b")`: params with required ones starred.
pub fn paramsSignature(a: Allocator, name: []const u8, params: []const ParamDef) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    w.print("{s}(", .{name}) catch return error.OutOfMemory;
    for (params, 0..) |p, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{s}{s}", .{ p.name, if (p.required) "*" else "" }) catch return error.OutOfMemory;
        if (try typeHint(a, p.schema)) |t| w.print(": {s}", .{t}) catch return error.OutOfMemory;
    }
    w.writeByte(')') catch return error.OutOfMemory;
    return aw.written();
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

pub const test_spec =
    \\{"id":"t","root":"Stack","schema":{
    \\ "properties":{"Stack":{"$ref":"#/$defs/Stack"},"Button":{"$ref":"#/$defs/Button"},"Input":{"$ref":"#/$defs/Input"}},
    \\ "$defs":{
    \\  "Stack":{"type":"object","properties":{"children":{"type":"array","items":{"anyOf":[{"$ref":"#/$defs/Button"}]}},"direction":{"type":"string","enum":["row","column"]}},"required":["children"]},
    \\  "Button":{"type":"object","properties":{"label":{"type":"string"},"action":{"$ref":"#/$defs/ActionExpression"}},"required":["label"]},
    \\  "Input":{"type":"object","properties":{"name":{"type":"string"},"value":{"type":"string"}},"required":["name"]},
    \\  "ActionExpression":{"anyOf":[{"type":"object","properties":{"type":{"type":"string"}},"required":["type"]}]}
    \\ },
    \\ "functions":{"Upper":{"params":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]},"returns":{"type":"string"}}},
    \\ "actions":{"Copy":{"params":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}}
    \\},
    \\"components":{"Input":{"signature":"Input(name: string, value?: $binding<string>)","description":"A field"}}}
;

test "a LibrarySpec compiles to positional params and a call registry" {
    var lib = try Library.fromSpecJson(testing.allocator, test_spec);
    defer lib.deinit();
    try testing.expectEqualStrings("Stack", lib.root.?);
    try testing.expectEqual(@as(usize, 3), lib.components.count());
    const stack = lib.component("Stack").?;
    try testing.expectEqualStrings("children", stack.params[0].name);
    try testing.expect(stack.params[0].required);
    try testing.expect(!stack.params[1].required);
    // The action $ref is inlined, the component $ref is kept.
    const action = lib.component("Button").?.params[1].schema.?;
    try testing.expect(action.object.get("anyOf") != null);
    try testing.expect(lib.component("Input").?.isBindable("value"));
    try testing.expect(!lib.component("Input").?.isBindable("name"));
    try testing.expectEqual(CallKind.function, lib.call("Upper").?.kind);
    try testing.expectEqual(CallKind.action, lib.call("Copy").?.kind);
    try testing.expect(lib.call("Each").?.lazy);
    try testing.expect(lib.call("Count").?.builtin);
    const sig = try paramsSignature(lib.arena(), "Stack", stack.params);
    try testing.expectEqualStrings("Stack(children*: array, direction: \"row\"|\"column\")", sig);
}
