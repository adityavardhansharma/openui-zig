//! Schema-aware materialization: one pass that lowers parsed statements to a render tree.
//!
//! It resolves references (hoisting, cycles, unresolved names), maps positional
//! arguments to named props, validates them against the library (section 8.4), and keeps
//! runtime expressions (state, operators, built-ins, actions) as AST for the evaluator.
//!
//! - components become `Element`s
//! - literals, arrays, and objects become plain values
//! - runtime expressions stay AST (`Value.expr`)
//! - unresolved references become null (and are left out of arrays)

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const errors = @import("errors.zig");
const library = @import("library.zig");
const schema = @import("schema.zig");
const value_mod = @import("value.zig");
const Node = ast.Node;
const Value = value_mod.Value;
const Field = value_mod.Field;
const Element = value_mod.Element;
const Library = library.Library;

pub const Ctx = struct {
    arena: Allocator,
    lib: *const Library,
    /// Statement name to its expression (a state declaration's default).
    syms: *const std.StringArrayHashMapUnmanaged(*const Node),
    reporter: schema.Reporter,
    unresolved: std.ArrayList([]const u8) = .empty,
    /// Value statements not yet reached from the entry.
    unreached: ?*std.StringArrayHashMapUnmanaged(void) = null,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    memo_value: std.StringHashMapUnmanaged(Value) = .empty,
    memo_expr: std.StringHashMapUnmanaged(*const Node) = .empty,

    fn new(ctx: *Ctx, node: Node) Allocator.Error!*const Node {
        const n = try ctx.arena.create(Node);
        n.* = node;
        return n;
    }

    fn report(ctx: *Ctx, component: []const u8, path: []const u8, issue: schema.Issue) Allocator.Error!void {
        return ctx.reporter.report(component, path, issue);
    }

    fn isRuntimeCall(ctx: *const Ctx, name: []const u8) bool {
        return ctx.lib.call(name) != null or builtins.isReservedCall(name);
    }

    fn componentNames(ctx: *Ctx) Allocator.Error!?[]const u8 {
        const names = ctx.lib.components.keys();
        if (names.len == 0) return null;
        return try std.mem.join(ctx.arena, ", ", names);
    }

    /// Runs `f` with errors attributed to statement `id`.
    fn withStatement(ctx: *Ctx, id: []const u8) ?[]const u8 {
        const prev = ctx.reporter.statement_id;
        ctx.reporter.statement_id = id;
        return prev;
    }
};

const Mode = enum { value, expr };

/// Tags an element with the statement it came from. An element already tagged with
/// another statement is a shared node reached through an alias (`b = a`): copy it.
pub fn withStatementId(arena: Allocator, el: *Element, id: []const u8) Allocator.Error!*Element {
    if (el.statement_id == null or std.mem.eql(u8, el.statement_id.?, id)) {
        el.statement_id = id;
        return el;
    }
    const copy = try arena.create(Element);
    copy.* = el.*;
    copy.statement_id = id;
    return copy;
}

const Resolved = union(enum) { value: Value, node: *const Node };

/// Resolves a reference: inlines the statement, detects cycles, and turns references to
/// Query and Mutation statements into runtime references. Memoized per pass, except for
/// results that met an unresolved reference (they depend on the path taken).
fn resolveRef(ctx: *Ctx, name: []const u8, mode: Mode) Allocator.Error!Resolved {
    const target = ctx.syms.get(name);
    if (ctx.visited.contains(name) or target == null) {
        try ctx.unresolved.append(ctx.arena, name);
        return switch (mode) {
            .expr => .{ .node = try ctx.new(.{ .ph = name }) },
            .value => .{ .value = .null },
        };
    }
    if (ctx.unreached) |u| _ = u.orderedRemove(name);
    const t = target.?;
    if (t.* == .comp and builtins.isReservedCall(t.comp.name)) {
        const kind: ast.RefKind = if (std.mem.eql(u8, t.comp.name, "Mutation")) .mutation else .query;
        const node = try ctx.new(.{ .runtime_ref = .{ .name = name, .kind = kind } });
        return switch (mode) {
            .expr => .{ .node = node },
            .value => .{ .value = .{ .expr = node } },
        };
    }
    switch (mode) {
        .value => if (ctx.memo_value.get(name)) |v| return .{ .value = v },
        .expr => if (ctx.memo_expr.get(name)) |n| return .{ .node = n },
    }

    try ctx.visited.put(ctx.arena, name, {});
    defer _ = ctx.visited.remove(name);
    const prev = ctx.withStatement(name);
    defer ctx.reporter.statement_id = prev;
    const unresolved_before = ctx.unresolved.items.len;
    switch (mode) {
        .value => {
            var v = try materializeValue(ctx, t);
            if (v == .element) v = .{ .element = try withStatementId(ctx.arena, v.element, name) };
            if (ctx.unresolved.items.len == unresolved_before) try ctx.memo_value.put(ctx.arena, name, v);
            return .{ .value = v };
        },
        .expr => {
            const n = try materializeExpr(ctx, t);
            if (ctx.unresolved.items.len == unresolved_before) try ctx.memo_expr.put(ctx.arena, name, n);
            return .{ .node = n };
        },
    }
}

/// Binds positional arguments to parameter names; extra arguments are dropped.
pub fn nameArgs(arena: Allocator, args: []const *const Node, params: []const library.ParamDef) Allocator.Error![]const ast.NamedArg {
    const n = @min(args.len, params.len);
    const out = try arena.alloc(ast.NamedArg, n);
    for (out, 0..) |*o, i| o.* = .{ .name = params[i].name, .node = args[i] };
    return out;
}

/// A literal tree's value: `[1, "a"]` is the array `[1, "a"]`.
pub fn literalValue(arena: Allocator, node: *const Node) Allocator.Error!?Value {
    return switch (node.*) {
        .str => |s| .{ .string = s },
        .num => |x| .{ .number = x },
        .boolean => |b| .{ .boolean = b },
        .null => .null,
        .arr => |els| blk: {
            const out = try arena.alloc(Value, els.len);
            for (els, out) |e, *o| o.* = (try literalValue(arena, e)) orelse break :blk null;
            break :blk .{ .array = out };
        },
        .obj => |entries| blk: {
            const out = try arena.alloc(Field, entries.len);
            for (entries, out) |e, *o| o.* = .{ .key = e.key, .value = (try literalValue(arena, e.value)) orelse break :blk null };
            break :blk try Value.objectFrom(arena, out);
        },
        else => null,
    };
}

/// The literal tree for a data value.
pub fn toLiteral(arena: Allocator, v: Value) Allocator.Error!*const Node {
    const n = try arena.create(Node);
    n.* = switch (v) {
        .string => |s| .{ .str = s },
        .number => |x| .{ .num = x },
        .boolean => |b| .{ .boolean = b },
        .array => |items| blk: {
            const out = try arena.alloc(*const Node, items.len);
            for (items, out) |item, *o| o.* = try toLiteral(arena, item);
            break :blk .{ .arr = out };
        },
        .object => |fields| blk: {
            const out = try arena.alloc(ast.Entry, fields.len);
            for (fields, out) |f, *o| o.* = .{ .key = f.key, .value = try toLiteral(arena, f.value) };
            break :blk .{ .obj = out };
        },
        else => .null,
    };
    return n;
}

/// Checks a library function's or action's literal arguments when parsing (section
/// 3.6). Returns the named arguments, or null when the call is invalid.
pub fn mapCallArgs(ctx: *Ctx, name: []const u8, args: []const *const Node, def: library.CallDef) Allocator.Error!?[]const ast.NamedArg {
    const params = def.params;
    if (args.len > params.len) try ctx.report(name, "", .{ .excess_args = .{ .declared = params.len, .got = args.len } });
    var mapped: std.ArrayList(ast.NamedArg) = .empty;
    try mapped.appendSlice(ctx.arena, try nameArgs(ctx.arena, args, params));
    var invalid = false;
    const errors_before = ctx.reporter.list.items.len;
    for (params) |p| {
        var index: ?usize = null;
        for (mapped.items, 0..) |m, i| if (std.mem.eql(u8, m.name, p.name)) {
            index = i;
        };
        const lit: Value = if (index) |i|
            (try literalValue(ctx.arena, mapped.items[i].node)) orelse continue
        else
            .null;
        const path = try std.fmt.allocPrint(ctx.arena, "/{s}", .{p.name});
        if (lit == .null) {
            if (!p.required or p.default != null) continue;
            const sig = try library.paramsSignature(ctx.arena, name, params);
            try ctx.report(name, path, if (index != null) .{ .null_required = sig } else .{ .missing_required = sig });
            invalid = true;
            continue;
        }
        const checked = try schema.validate(&ctx.reporter, lit, p.schema, name, path);
        const next: schema.Resolution = if (checked) |c| .{ .value = c } else try schema.resolveInvalid(ctx.arena, p.required, p.schema);
        switch (next) {
            .invalid => invalid = true,
            .omit => _ = mapped.orderedRemove(index.?),
            .value => |v| if (!v.identical(lit)) {
                mapped.items[index.?].node = try toLiteral(ctx.arena, v);
            },
        }
    }
    // An action never runs with a value the model did not write.
    if (def.kind == .action and ctx.reporter.list.items.len > errors_before) invalid = true;
    return if (invalid) null else mapped.items;
}

/// A built-in, library function, or action call: named arguments for the runtime.
fn materializeCall(ctx: *Ctx, c: ast.Comp, scoped: []const []const u8) Allocator.Error!*const Node {
    const args = try ctx.arena.alloc(*const Node, c.args.len);
    for (c.args, args) |a, *o| o.* = try materializeExprScoped(ctx, a, scoped);
    const def = ctx.lib.call(c.name) orelse return ctx.new(.{ .comp = .{ .name = c.name, .args = args, .is_fn = c.is_fn } });
    if (def.lazy) return ctx.new(.{ .comp = .{ .name = c.name, .args = args, .is_fn = c.is_fn } });
    // Built-ins coerce their arguments, so only library calls are checked.
    const mapped = if (def.builtin)
        try nameArgs(ctx.arena, args, def.params)
    else
        try mapCallArgs(ctx, c.name, args, def);
    if (mapped) |m| return ctx.new(.{ .comp = .{ .name = c.name, .args = args, .mapped = m, .is_fn = c.is_fn } });
    // An invalid action is an empty plan, a no-op; an invalid function call is null.
    if (def.kind == .action) {
        const empty = try ctx.new(.{ .arr = &.{} });
        return ctx.new(.{ .comp = .{ .name = "Action", .args = try ctx.arena.dupe(*const Node, &.{empty}) } });
    }
    return ctx.new(.null);
}

/// `@Each(array, varName, template)`: the loop variable is in scope inside the template.
fn materializeLazyBuiltin(ctx: *Ctx, c: ast.Comp, scoped: []const []const u8) Allocator.Error!?*const Node {
    const def = ctx.lib.call(c.name) orelse return null;
    if (def.kind != .function or !def.lazy or c.args.len < 3) return null;
    const var_name: []const u8 = switch (c.args[1].*) {
        .ref => |r| r,
        .str => |s| s,
        else => return null,
    };
    const next_scope = try ctx.arena.alloc([]const u8, scoped.len + 1);
    @memcpy(next_scope[0..scoped.len], scoped);
    next_scope[scoped.len] = var_name;
    const args = try ctx.arena.alloc(*const Node, c.args.len);
    for (c.args, args, 0..) |a, *o, i| o.* = if (i == 1) a else try materializeExprScoped(ctx, a, next_scope);
    return try ctx.new(.{ .comp = .{ .name = c.name, .args = args, .is_fn = c.is_fn } });
}

fn inScope(scoped: []const []const u8, name: []const u8) bool {
    for (scoped) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn materializeExprScoped(ctx: *Ctx, node: *const Node, scoped: []const []const u8) Allocator.Error!*const Node {
    switch (node.*) {
        .ref => |name| {
            if (inScope(scoped, name)) return node;
            return (try resolveRef(ctx, name, .expr)).node;
        },
        .comp => |c| {
            if (c.is_fn and !ctx.isRuntimeCall(c.name)) {
                try ctx.report(c.name, "", .unknown_function);
                return ctx.new(.null);
            }
            if (try materializeLazyBuiltin(ctx, c, scoped)) |n| return n;
            if (ctx.isRuntimeCall(c.name)) return materializeCall(ctx, c, scoped);
            const args = try ctx.arena.alloc(*const Node, c.args.len);
            for (c.args, args) |a, *o| o.* = try materializeExprScoped(ctx, a, scoped);
            if (ctx.lib.component(c.name)) |comp| {
                return ctx.new(.{ .comp = .{ .name = c.name, .args = args, .mapped = try nameArgs(ctx.arena, args, comp.params) } });
            }
            // An unknown component in a computed expression stays for the error to point at.
            try ctx.report(c.name, "", .{ .unknown_component = try ctx.componentNames() });
            return ctx.new(.{ .comp = .{ .name = c.name, .args = args } });
        },
        .arr => |els| {
            const out = try ctx.arena.alloc(*const Node, els.len);
            for (els, out) |e, *o| o.* = try materializeExprScoped(ctx, e, scoped);
            return ctx.new(.{ .arr = out });
        },
        .obj => |entries| {
            const out = try ctx.arena.alloc(ast.Entry, entries.len);
            for (entries, out) |e, *o| o.* = .{ .key = e.key, .value = try materializeExprScoped(ctx, e.value, scoped) };
            return ctx.new(.{ .obj = out });
        },
        .binary => |b| return ctx.new(.{ .binary = .{
            .op = b.op,
            .left = try materializeExprScoped(ctx, b.left, scoped),
            .right = try materializeExprScoped(ctx, b.right, scoped),
        } }),
        .unary => |u| return ctx.new(.{ .unary = .{ .op = u.op, .operand = try materializeExprScoped(ctx, u.operand, scoped) } }),
        .ternary => |t| return ctx.new(.{ .ternary = .{
            .cond = try materializeExprScoped(ctx, t.cond, scoped),
            .then = try materializeExprScoped(ctx, t.then, scoped),
            .@"else" = try materializeExprScoped(ctx, t.@"else", scoped),
        } }),
        .member => |m| return ctx.new(.{ .member = .{ .obj = try materializeExprScoped(ctx, m.obj, scoped), .field = m.field } }),
        .index => |ix| return ctx.new(.{ .index = .{
            .obj = try materializeExprScoped(ctx, ix.obj, scoped),
            .index = try materializeExprScoped(ctx, ix.index, scoped),
        } }),
        .assign => |a| return ctx.new(.{ .assign = .{ .target = a.target, .value = try materializeExprScoped(ctx, a.value, scoped) } }),
        .str, .num, .boolean, .null, .ph, .state_ref, .runtime_ref => return node,
    }
}

/// Normalizes an expression for the runtime: references resolved, components given
/// named props. The structure is kept for evaluation.
pub fn materializeExpr(ctx: *Ctx, node: *const Node) Allocator.Error!*const Node {
    return materializeExprScoped(ctx, node, &.{});
}

/// True when a value still holds runtime expressions.
pub fn containsDynamic(v: Value) bool {
    return switch (v) {
        .expr, .binding => true,
        .array => |items| for (items) |item| {
            if (containsDynamic(item)) break true;
        } else false,
        .object => |fields| for (fields) |f| {
            if (containsDynamic(f.value)) break true;
        } else false,
        .element => |e| e.has_dynamic,
        else => false,
    };
}

fn setProp(arena: Allocator, props: *std.ArrayList(Field), key: []const u8, v: Value) Allocator.Error!void {
    for (props.items) |*f| if (std.mem.eql(u8, f.key, key)) {
        f.value = v;
        return;
    };
    try props.append(arena, .{ .key = key, .value = v });
}

fn findProp(props: []const Field, key: []const u8) ?Value {
    for (props) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
    return null;
}

/// Lowers a statement expression to a render value (see the file comment).
pub fn materializeValue(ctx: *Ctx, node: *const Node) Allocator.Error!Value {
    switch (node.*) {
        .ref => |name| return (try resolveRef(ctx, name, .value)).value,
        .str => |s| return .{ .string = s },
        .num => |x| return .{ .number = x },
        .boolean => |b| return .{ .boolean = b },
        .null, .ph => return .null,
        .arr => |els| {
            var items: std.ArrayList(Value) = .empty;
            try items.ensureTotalCapacity(ctx.arena, @max(els.len, 1)); // its own address
            for (els) |e| {
                if (e.* == .ph) continue;
                const v = try materializeValue(ctx, e);
                // Dropped components and unresolved references are left out of arrays.
                if (v == .null and (e.* == .comp or e.* == .ref)) continue;
                items.appendAssumeCapacity(v);
            }
            return .{ .array = items.items };
        },
        .obj => |entries| {
            const out = try ctx.arena.alloc(Field, entries.len);
            for (entries, out) |e, *o| o.* = .{ .key = e.key, .value = try materializeValue(ctx, e.value) };
            return Value.objectFrom(ctx.arena, out);
        },
        .comp => |c| {
            if (c.is_fn and !ctx.isRuntimeCall(c.name)) {
                try ctx.report(c.name, "", .unknown_function);
                return .null;
            }
            if (builtins.isReservedCall(c.name)) {
                try ctx.report(c.name, "", .inline_reserved);
                return .null;
            }
            if (ctx.isRuntimeCall(c.name)) {
                if (try materializeLazyBuiltin(ctx, c, &.{})) |n| return .{ .expr = n };
                return .{ .expr = try materializeCall(ctx, c, &.{}) };
            }
            const comp = ctx.lib.component(c.name) orelse {
                try ctx.report(c.name, "", .{ .unknown_component = try ctx.componentNames() });
                return .null;
            };
            return materializeComponent(ctx, c, comp);
        },
        .state_ref, .runtime_ref, .binary, .unary, .ternary, .member, .index, .assign => return .{ .expr = try materializeExpr(ctx, node) },
    }
}

fn materializeComponent(ctx: *Ctx, c: ast.Comp, comp: *const library.Component) Allocator.Error!Value {
    var props: std.ArrayList(Field) = .empty;
    try props.ensureTotalCapacity(ctx.arena, comp.params.len);
    var drop = false;
    const n = @min(comp.params.len, c.args.len);
    for (comp.params[0..n], c.args[0..n]) |p, arg| {
        const v = try materializeValue(ctx, arg);
        props.appendAssumeCapacity(.{ .key = p.name, .value = v });
        if (p.schema == null) continue;
        const path = try std.fmt.allocPrint(ctx.arena, "/{s}", .{p.name});
        if (try schema.validate(&ctx.reporter, v, p.schema, c.name, path)) |checked| {
            if (!checked.identical(v)) try setProp(ctx.arena, &props, p.name, checked);
            continue;
        }
        switch (try schema.resolveInvalid(ctx.arena, p.required, p.schema)) {
            .invalid => drop = true,
            .omit => {
                for (props.items, 0..) |f, i| if (std.mem.eql(u8, f.key, p.name)) {
                    _ = props.orderedRemove(i);
                    break;
                };
            },
            .value => |d| try setProp(ctx.arena, &props, p.name, d),
        }
    }
    if (c.args.len > comp.params.len) {
        try ctx.report(c.name, "", .{ .excess_args = .{ .declared = comp.params.len, .got = c.args.len } });
    }

    // Required props: a default fills a missing or null one, else the component drops.
    var missing = false;
    for (comp.params) |p| {
        if (!p.required) continue;
        const present = findProp(props.items, p.name);
        if (present != null and present.? != .null) continue;
        if (try schema.defaultValue(ctx.arena, p.schema)) |d| {
            try setProp(ctx.arena, &props, p.name, d);
            continue;
        }
        missing = true;
    }
    if (missing) {
        const sig = try library.paramsSignature(ctx.arena, c.name, comp.params);
        for (comp.params) |p| {
            if (!p.required) continue;
            const present = findProp(props.items, p.name);
            if (present != null and present.? != .null) continue;
            const path = try std.fmt.allocPrint(ctx.arena, "/{s}", .{p.name});
            try ctx.report(c.name, path, if (present != null) .{ .null_required = sig } else .{ .missing_required = sig });
        }
        return .null;
    }
    if (drop) return .null;

    var dynamic = false;
    for (props.items) |f| {
        if (containsDynamic(f.value)) dynamic = true;
    }
    const el = try ctx.arena.create(Element);
    el.* = .{
        .type_name = c.name,
        .props = props.items,
        .partial = ctx.reporter.partial,
        .has_dynamic = dynamic,
    };
    return .{ .element = el };
}
