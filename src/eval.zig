//! The evaluator (language.md, section 3): turns runtime expressions into values.
//!
//! It is framework-agnostic. A `Scope` supplies state and statement results; the
//! evaluator supplies operators, member access, the built-in functions, `@Each`, action
//! plans, library functions and actions, and two-way bindings.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const collate = @import("collate.zig");
const ecma = @import("ecma.zig");
const errors = @import("errors.zig");
const library = @import("library.zig");
const materialize = @import("materialize.zig");
const schema = @import("schema.zig");
const value_mod = @import("value.zig");
const Node = ast.Node;
const Value = value_mod.Value;
const Field = value_mod.Field;
const Element = value_mod.Element;
const Step = value_mod.Step;
const ActionPlan = value_mod.ActionPlan;
const Library = library.Library;

/// Where state and statement results come from.
pub const Scope = struct {
    ptr: ?*anyopaque = null,
    get_state: *const fn (ptr: ?*anyopaque, name: []const u8) Value,
    resolve_ref: *const fn (ptr: ?*anyopaque, name: []const u8) Value,

    fn nothing(_: ?*anyopaque, _: []const u8) Value {
        return .null;
    }

    /// A scope with no state and no statements: everything reads as null.
    pub const empty: Scope = .{ .get_state = nothing, .resolve_ref = nothing };
};

/// Receives the runtime errors of library function and action calls.
pub const ErrorSink = struct {
    ptr: *anyopaque,
    report: *const fn (ptr: *anyopaque, message: []const u8) void,
};

const Loop = struct {
    name: []const u8,
    value: Value,
    parent: ?*const Loop,
};

pub const Context = struct {
    arena: Allocator,
    lib: *const Library,
    scope: Scope = .empty,
    /// `$value` while a binding writes.
    value_override: ?Value = null,
    loop: ?*const Loop = null,
    on_error: ?ErrorSink = null,
    /// Component nesting depth while evaluating; bounded by `max_depth`.
    depth: u16 = 0,

    /// Deeper nesting (only reachable through a self-referencing state default, such as
    /// `$a = Card($a)`) stops with a runtime error instead of exhausting the stack.
    pub const max_depth = 128;

    fn reportError(ctx: *const Context, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const sink = ctx.on_error orelse return;
        sink.report(sink.ptr, try std.fmt.allocPrint(ctx.arena, fmt, args));
    }

    fn getState(ctx: *const Context, name: []const u8) Value {
        if (ctx.value_override) |v| if (std.mem.eql(u8, name, "$value")) return v;
        return ctx.scope.get_state(ctx.scope.ptr, name);
    }

    fn resolveRef(ctx: *const Context, name: []const u8) Value {
        var l = ctx.loop;
        while (l) |loop| : (l = loop.parent) {
            if (std.mem.eql(u8, loop.name, name)) return loop.value;
        }
        return ctx.scope.resolve_ref(ctx.scope.ptr, name);
    }
};

/// The `$value` reference a bound prop writes through.
pub const value_ref: Node = .{ .state_ref = "$value" };

// ─── Core evaluation ────────────────────────────────────────────────────────

pub fn evaluate(ctx: *const Context, node: *const Node) Allocator.Error!Value {
    const a = ctx.arena;
    switch (node.*) {
        .str => |s| return .{ .string = s },
        .num => |x| return .{ .number = x },
        .boolean => |b| return .{ .boolean = b },
        .null, .ph => return .null,
        .state_ref => |name| return ctx.getState(name),
        .ref => |name| return ctx.resolveRef(name),
        .runtime_ref => |r| return ctx.resolveRef(r.name),
        .arr => |els| {
            const out = try Value.allocItems(Value, a, els.len);
            for (els, out) |e, *o| o.* = try evaluate(ctx, e);
            return .{ .array = out };
        },
        .obj => |entries| {
            const out = try Value.allocItems(Field, a, entries.len);
            for (entries, out) |e, *o| o.* = .{ .key = e.key, .value = try evaluate(ctx, e.value) };
            return Value.objectFrom(a, out);
        },
        .comp => |c| return evaluateCall(ctx, c),
        .binary => |b| {
            if (b.op == .@"and") {
                const left = try evaluate(ctx, b.left);
                return if (left.truthy()) evaluate(ctx, b.right) else left;
            }
            if (b.op == .@"or") {
                const left = try evaluate(ctx, b.left);
                return if (left.truthy()) left else evaluate(ctx, b.right);
            }
            const left = try evaluate(ctx, b.left);
            const right = try evaluate(ctx, b.right);
            return binary(a, b.op, left, right);
        },
        .unary => |u| {
            const v = try evaluate(ctx, u.operand);
            return switch (u.op) {
                .not => .{ .boolean = !v.truthy() },
                .neg => .{ .number = -v.toNumber() },
            };
        },
        .ternary => |t| {
            const cond = try evaluate(ctx, t.cond);
            return evaluate(ctx, if (cond.truthy()) t.then else t.@"else");
        },
        .member => |m| return member(try evaluate(ctx, m.obj), m.field, a),
        .index => |ix| {
            const obj = try evaluate(ctx, ix.obj);
            const idx = try evaluate(ctx, ix.index);
            if (obj == .null or idx == .null) return .null;
            if (obj == .array) {
                const n = idx.toNumber();
                if (n < 0 or n != @floor(n) or n >= @as(f64, @floatFromInt(obj.array.len))) return .null;
                return obj.array[@intFromFloat(n)];
            }
            return property(obj, try idx.toString(a));
        },
        .assign => |asg| return .{ .binding = .{ .target = asg.target, .expr = asg.value } },
    }
}

pub fn binary(a: Allocator, op: ast.BinaryOp, left: Value, right: Value) Allocator.Error!Value {
    switch (op) {
        .add => {
            if (left == .string or right == .string) {
                // null joins as "", so `"total: " + null` is "total: ".
                const l = if (left == .null) "" else try left.toString(a);
                const r = if (right == .null) "" else try right.toString(a);
                return .{ .string = try std.mem.concat(a, u8, &.{ l, r }) };
            }
            return .{ .number = left.toNumber() + right.toNumber() };
        },
        .sub => return .{ .number = left.toNumber() - right.toNumber() },
        .mul => return .{ .number = left.toNumber() * right.toNumber() },
        // A divisor of 0 gives 0, not Infinity or NaN.
        .div => return .{ .number = if (right.toNumber() == 0) 0 else left.toNumber() / right.toNumber() },
        .mod => return .{ .number = if (right.toNumber() == 0) 0 else ecma.remainder(left.toNumber(), right.toNumber()) },
        .eq => return .{ .boolean = left.looseEquals(right, a) },
        .neq => return .{ .boolean = !left.looseEquals(right, a) },
        .gt => return .{ .boolean = left.toNumber() > right.toNumber() },
        .lt => return .{ .boolean = left.toNumber() < right.toNumber() },
        .ge => return .{ .boolean = left.toNumber() >= right.toNumber() },
        .le => return .{ .boolean = left.toNumber() <= right.toNumber() },
        .@"and", .@"or" => unreachable, // short-circuit, handled by `evaluate`
    }
}

/// `obj[key]` for a string key: object fields, array and string indexes and lengths.
pub fn property(obj: Value, key: []const u8) Value {
    switch (obj) {
        .object => return obj.get(key) orelse .null,
        .array => |items| {
            if (std.mem.eql(u8, key, "length")) return .{ .number = @floatFromInt(items.len) };
            const i = std.fmt.parseInt(usize, key, 10) catch return .null;
            return if (i < items.len) items[i] else .null;
        },
        .string => |s| {
            if (std.mem.eql(u8, key, "length")) return .{ .number = @floatFromInt(utf16Length(s)) };
            const i = std.fmt.parseInt(usize, key, 10) catch return .null;
            return if (i < s.len and s[i] < 0x80) .{ .string = s[i .. i + 1] } else .null;
        },
        else => return .null,
    }
}

/// A string's JavaScript length (UTF-16 code units).
fn utf16Length(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = ecma.decodeAt(s, i);
        n += if (d.cp > 0xFFFF) 2 else 1;
        i += d.len;
    }
    return n;
}

/// `a.b`: a field, an array pluck (`rows.name`), or `.length`. Null on null and on
/// component instances.
pub fn member(obj: Value, field: []const u8, a: Allocator) Allocator.Error!Value {
    switch (obj) {
        .null => return .null,
        .array => |items| {
            if (std.mem.eql(u8, field, "length")) return .{ .number = @floatFromInt(items.len) };
            const out = try a.alloc(Value, items.len);
            for (items, out) |item, *o| o.* = if (item == .null) .null else property(item, field);
            return .{ .array = out };
        },
        .element => return .null,
        else => return property(obj, field),
    }
}

/// A dot path (`"customer.name"`) read from an element of `@Sort` or `@Filter`.
fn resolveField(obj: Value, path: []const u8) ?Value {
    if (path.len == 0 or obj == .null) return null;
    var cur = obj;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |p| {
        if (cur == .null) return null;
        cur = switch (cur) {
            .object => cur.get(p) orelse return null,
            .array, .string => property(cur, p),
            else => return null,
        };
    }
    return cur;
}

// ─── Calls ──────────────────────────────────────────────────────────────────

fn evaluateCall(ctx: *const Context, c: ast.Comp) Allocator.Error!Value {
    if (builtins.function(c.name)) |f| {
        if (f == .Each) return each(ctx, c.args);
        return callBuiltin(ctx, f, try namedArgs(ctx, c, f.params()));
    }
    if (builtins.isBuiltinStep(c.name)) return .{ .plan = try actionCall(ctx, c) };
    if (ctx.lib.functions.getPtr(c.name)) |f| return callFunction(ctx, f, c);
    if (ctx.lib.actions.getPtr(c.name)) |act| return .{ .plan = try customAction(ctx, act, c) };
    if (c.mapped) |mapped| {
        const comp = ctx.lib.component(c.name);
        const props = try ctx.arena.alloc(Field, mapped.len);
        for (mapped, props) |m, *p| {
            const bindable = if (comp) |cd| cd.isBindable(m.name) else false;
            p.* = .{ .key = m.name, .value = if (m.node.* == .state_ref)
                (if (bindable) .{ .binding = .{ .target = m.node.state_ref, .expr = &value_ref } } else ctx.getState(m.node.state_ref))
            else
                try evaluate(ctx, m.node) };
        }
        const el = try ctx.arena.create(Element);
        el.* = .{ .type_name = c.name, .props = props, .has_dynamic = true };
        return .{ .element = try evaluateElementWith(ctx, el, null) };
    }
    return .null;
}

/// Arguments by parameter name (named by the parser, or here for raw trees).
fn namedArgs(ctx: *const Context, c: ast.Comp, params: []const []const u8) Allocator.Error![]const Field {
    if (c.mapped) |mapped| {
        const out = try ctx.arena.alloc(Field, mapped.len);
        for (mapped, out) |m, *o| o.* = .{ .key = m.name, .value = try evaluate(ctx, m.node) };
        return out;
    }
    const n = @min(c.args.len, params.len);
    const out = try ctx.arena.alloc(Field, n);
    for (out, 0..) |*o, i| o.* = .{ .key = params[i], .value = try evaluate(ctx, c.args[i]) };
    return out;
}

fn argOf(args: []const Field, name: []const u8) Value {
    for (args) |f| if (std.mem.eql(u8, f.key, name)) return f.value;
    return .null;
}

fn isNumeric(v: Value) bool {
    return switch (v) {
        .number => true,
        .string => |s| s.len > 0 and !std.math.isNan(ecma.stringToNumber(s)),
        else => false,
    };
}

fn elementwise(a: Allocator, v: Value, comptime f: fn (f64, f64) f64, arg: f64) Allocator.Error!Value {
    if (v == .array) {
        const out = try a.alloc(Value, v.array.len);
        for (v.array, out) |item, *o| o.* = try elementwise(a, item, f, arg);
        return .{ .array = out };
    }
    return .{ .number = f(v.toNumber(), arg) };
}

fn roundTo(x: f64, factor: f64) f64 {
    return ecma.mathRound(x * factor) / factor;
}
fn absOf(x: f64, _: f64) f64 {
    return @abs(x);
}
fn floorOf(x: f64, _: f64) f64 {
    return @floor(x);
}
fn ceilOf(x: f64, _: f64) f64 {
    return @ceil(x);
}

const SortContext = struct {
    field: []const u8,
    desc: bool,
    arena: Allocator,

    fn key(s: SortContext, v: Value) Value {
        if (s.field.len == 0) return v;
        return resolveField(v, s.field) orelse .null;
    }

    fn lessThan(s: SortContext, a: Value, b: Value) bool {
        const av = s.key(a);
        const bv = s.key(b);
        var order: std.math.Order = undefined;
        if (isNumeric(av) and isNumeric(bv)) {
            order = std.math.order(av.toNumber(), bv.toNumber());
        } else {
            const as = if (av == .null) "" else av.toString(s.arena) catch "";
            const bs = if (bv == .null) "" else bv.toString(s.arena) catch "";
            order = collate.compare(as, bs);
        }
        return if (s.desc) order == .gt else order == .lt;
    }
};

fn callBuiltin(ctx: *const Context, f: builtins.Function, args: []const Field) Allocator.Error!Value {
    const a = ctx.arena;
    switch (f) {
        .Count => {
            const arr = argOf(args, "array");
            return .{ .number = if (arr == .array) @floatFromInt(arr.array.len) else 0 };
        },
        .First, .Last => {
            const arr = argOf(args, "array");
            if (arr != .array or arr.array.len == 0) return .null;
            return if (f == .First) arr.array[0] else arr.array[arr.array.len - 1];
        },
        .Sum, .Avg, .Min, .Max => {
            const nums = argOf(args, "numbers");
            if (nums != .array or nums.array.len == 0) return .{ .number = 0 };
            var acc: f64 = if (f == .Min or f == .Max) nums.array[0].toNumber() else 0;
            for (nums.array) |item| {
                const x = item.toNumber();
                acc = switch (f) {
                    .Sum, .Avg => acc + x,
                    .Min => @min(acc, x),
                    else => @max(acc, x),
                };
            }
            if (f == .Avg) acc /= @floatFromInt(nums.array.len);
            return .{ .number = acc };
        },
        .Sort => {
            const arr = argOf(args, "array");
            if (arr != .array) return arr;
            const field = argOf(args, "field");
            const direction = argOf(args, "direction");
            const sorted = try a.dupe(Value, arr.array);
            const sc: SortContext = .{
                .field = if (field == .null) "" else try field.toString(a),
                .desc = direction != .null and std.mem.eql(u8, try direction.toString(a), "desc"),
                .arena = a,
            };
            std.sort.block(Value, sorted, sc, SortContext.lessThan); // stable, as Array.prototype.sort
            return .{ .array = sorted };
        },
        .Filter => {
            const arr = argOf(args, "array");
            if (arr != .array) return .{ .array = &.{} };
            const field_v = argOf(args, "field");
            const field = if (field_v == .null) "" else try field_v.toString(a);
            const op_v = argOf(args, "operator");
            const op = if (op_v == .null) "==" else try op_v.toString(a);
            const target = argOf(args, "value");
            var out: std.ArrayList(Value) = .empty;
            for (arr.array) |item| {
                const v = if (field.len == 0) item else resolveField(item, field) orelse .null;
                const keep = if (std.mem.eql(u8, op, "=="))
                    v.looseEquals(target, a)
                else if (std.mem.eql(u8, op, "!="))
                    !v.looseEquals(target, a)
                else if (std.mem.eql(u8, op, ">"))
                    v.toNumber() > target.toNumber()
                else if (std.mem.eql(u8, op, "<"))
                    v.toNumber() < target.toNumber()
                else if (std.mem.eql(u8, op, ">="))
                    v.toNumber() >= target.toNumber()
                else if (std.mem.eql(u8, op, "<="))
                    v.toNumber() <= target.toNumber()
                else if (std.mem.eql(u8, op, "contains"))
                    std.mem.indexOf(u8, if (v == .null) "" else try v.toString(a), if (target == .null) "" else try target.toString(a)) != null
                else
                    false;
                if (keep) try out.append(a, item);
            }
            return .{ .array = out.items };
        },
        .Round => {
            const d = argOf(args, "decimals");
            const decimals = if (d == .null) 0 else d.toNumber();
            return elementwise(a, argOf(args, "number"), roundTo, std.math.pow(f64, 10, decimals));
        },
        .Abs => return elementwise(a, argOf(args, "number"), absOf, 0),
        .Floor => return elementwise(a, argOf(args, "number"), floorOf, 0),
        .Ceil => return elementwise(a, argOf(args, "number"), ceilOf, 0),
        .Each => unreachable, // lazy, see `each`
    }
}

/// `@Each(array, varName, template)`. The element is put into the template before any
/// deferred evaluation, so an action in the template captures its own element.
fn each(ctx: *const Context, args: []const *const Node) Allocator.Error!Value {
    if (args.len < 3) return .{ .array = &.{} };
    const arr = try evaluate(ctx, args[0]);
    if (arr != .array) return .{ .array = &.{} };
    const var_name: []const u8 = switch (args[1].*) {
        .ref => |r| r,
        .str => |s| s,
        else => return .{ .array = &.{} },
    };
    const out = try ctx.arena.alloc(Value, arr.array.len);
    for (arr.array, out) |item, *o| {
        const template = try substitute(ctx.arena, args[2], var_name, item);
        const loop: Loop = .{ .name = var_name, .value = item, .parent = ctx.loop };
        var child = ctx.*;
        child.loop = &loop;
        const v = try evaluate(&child, template);
        o.* = if (v == .element) .{ .element = try evaluateElementWith(&child, v.element, null) } else v;
    }
    return .{ .array = out };
}

/// Replaces references to a loop variable with its value, so deferred expressions (a
/// `@Set` value evaluated on click) keep it.
fn substitute(a: Allocator, node: *const Node, name: []const u8, v: Value) Allocator.Error!*const Node {
    const S = struct {
        fn new(arena: Allocator, n: Node) Allocator.Error!*const Node {
            const p = try arena.create(Node);
            p.* = n;
            return p;
        }
    };
    switch (node.*) {
        .ref => |r| return if (std.mem.eql(u8, r, name)) literalOf(a, v) else node,
        .member => |m| {
            const obj = try substitute(a, m.obj, name, v);
            if (obj.* == .obj) for (obj.obj) |e| if (std.mem.eql(u8, e.key, m.field)) return e.value;
            return S.new(a, .{ .member = .{ .obj = obj, .field = m.field } });
        },
        .index => |ix| return S.new(a, .{ .index = .{ .obj = try substitute(a, ix.obj, name, v), .index = try substitute(a, ix.index, name, v) } }),
        .binary => |b| return S.new(a, .{ .binary = .{ .op = b.op, .left = try substitute(a, b.left, name, v), .right = try substitute(a, b.right, name, v) } }),
        .unary => |u| return S.new(a, .{ .unary = .{ .op = u.op, .operand = try substitute(a, u.operand, name, v) } }),
        .ternary => |t| return S.new(a, .{ .ternary = .{
            .cond = try substitute(a, t.cond, name, v),
            .then = try substitute(a, t.then, name, v),
            .@"else" = try substitute(a, t.@"else", name, v),
        } }),
        .arr => |els| {
            const out = try a.alloc(*const Node, els.len);
            for (els, out) |e, *o| o.* = try substitute(a, e, name, v);
            return S.new(a, .{ .arr = out });
        },
        .obj => |entries| {
            const out = try a.alloc(ast.Entry, entries.len);
            for (entries, out) |e, *o| o.* = .{ .key = e.key, .value = try substitute(a, e.value, name, v) };
            return S.new(a, .{ .obj = out });
        },
        .comp => |c| {
            const args = try a.alloc(*const Node, c.args.len);
            for (c.args, args) |arg, *o| o.* = try substitute(a, arg, name, v);
            var mapped: ?[]const ast.NamedArg = null;
            if (c.mapped) |m| {
                const out = try a.alloc(ast.NamedArg, m.len);
                for (m, out) |x, *o| o.* = .{ .name = x.name, .node = try substitute(a, x.node, name, v) };
                mapped = out;
            }
            return S.new(a, .{ .comp = .{ .name = c.name, .args = args, .mapped = mapped, .is_fn = c.is_fn } });
        },
        .assign => |asg| return S.new(a, .{ .assign = .{ .target = asg.target, .value = try substitute(a, asg.value, name, v) } }),
        else => return node,
    }
}

/// A literal tree for a data value; other values (components) cannot be inlined and
/// stay references resolved through the loop scope.
fn literalOf(a: Allocator, v: Value) Allocator.Error!*const Node {
    return switch (v) {
        .null, .boolean, .number, .string, .array, .object => materialize.toLiteral(a, v),
        else => blk: {
            const n = try a.create(Node);
            n.* = .null;
            break :blk n;
        },
    };
}

// ─── Actions ────────────────────────────────────────────────────────────────

fn onePlan(a: Allocator, step: ?Step) Allocator.Error!*const ActionPlan {
    const plan = try a.create(ActionPlan);
    plan.* = .{ .steps = if (step) |s| try a.dupe(Step, &.{s}) else &.{} };
    return plan;
}

/// A built-in action call is a one-action plan (an invalid one, an empty plan);
/// `Action([...])` flattens its list.
fn actionCall(ctx: *const Context, c: ast.Comp) Allocator.Error!*const ActionPlan {
    const a = ctx.arena;
    if (std.mem.eql(u8, c.name, "Action")) {
        const list = if (c.args.len > 0) try evaluate(ctx, c.args[0]) else Value{ .array = &.{} };
        var steps: std.ArrayList(Step) = .empty;
        if (list == .array) for (list.array) |item| switch (item) {
            .plan => |p| try steps.appendSlice(a, p.steps),
            .object => if (try legacyStep(a, item)) |s| try steps.append(a, s),
            else => {},
        };
        const plan = try a.create(ActionPlan);
        plan.* = .{ .steps = steps.items };
        return plan;
    }
    const st = builtins.step(c.name).?;
    switch (st) {
        .ToAssistant => {
            const args = try namedArgs(ctx, c, st.params());
            const message = argOf(args, "message");
            const context = argOf(args, "context");
            return onePlan(a, .{ .to_assistant = .{
                .message = if (message == .null) "" else try message.toString(a),
                .context = if (context == .null) null else context,
            } });
        },
        .OpenUrl => {
            const url = argOf(try namedArgs(ctx, c, st.params()), "url");
            return onePlan(a, .{ .open_url = .{ .url = if (url == .null) "" else try url.toString(a) } });
        },
        .Run => {
            if (c.args.len == 0 or c.args[0].* != .runtime_ref) return onePlan(a, null);
            const r = c.args[0].runtime_ref;
            return onePlan(a, .{ .run = .{ .statement_id = r.name, .kind = r.kind } });
        },
        .Set => {
            if (c.args.len < 2 or c.args[0].* != .state_ref) return onePlan(a, null);
            return onePlan(a, .{ .set = .{ .target = c.args[0].state_ref, .value = c.args[1] } });
        },
        .Reset => {
            var targets: std.ArrayList([]const u8) = .empty;
            for (c.args) |arg| if (arg.* == .state_ref) try targets.append(a, arg.state_ref);
            if (targets.items.len == 0) return onePlan(a, null);
            return onePlan(a, .{ .reset = .{ .targets = targets.items } });
        },
    }
}

/// A legacy step object inside `Action([...])` (`{type: "open_url", url}`). Custom
/// actions cannot be written as data: only a real call makes one.
fn legacyStep(a: Allocator, obj: Value) Allocator.Error!?Step {
    const t = obj.get("type") orelse return null;
    if (t != .string) return null;
    if (std.mem.eql(u8, t.string, "continue_conversation")) {
        const m = obj.get("message") orelse Value.null;
        const ctx_v = obj.get("context") orelse Value.null;
        return .{ .to_assistant = .{ .message = if (m == .null) "" else try m.toString(a), .context = if (ctx_v == .null) null else ctx_v } };
    }
    if (std.mem.eql(u8, t.string, "open_url")) {
        const u = obj.get("url") orelse Value.null;
        return .{ .open_url = .{ .url = if (u == .null) "" else try u.toString(a) } };
    }
    if (std.mem.eql(u8, t.string, "reset")) {
        const list = obj.get("targets") orelse return null;
        if (list != .array) return null;
        var targets: std.ArrayList([]const u8) = .empty;
        for (list.array) |x| if (x == .string) try targets.append(a, x.string);
        return .{ .reset = .{ .targets = targets.items } };
    }
    if (std.mem.eql(u8, t.string, "run")) {
        const id = obj.get("statementId") orelse return null;
        if (id != .string) return null;
        const kind = obj.get("refType") orelse Value.null;
        const is_mutation = kind == .string and std.mem.eql(u8, kind.string, "mutation");
        return .{ .run = .{ .statement_id = id.string, .kind = if (is_mutation) .mutation else .query } };
    }
    return null;
}

/// The params of a library call: evaluated, explicit nulls for optional params removed.
fn callArgs(ctx: *const Context, c: ast.Comp, params_schema: std.json.Value) Allocator.Error![]const Field {
    const props = library.objectField(params_schema, "properties");
    const names: []const []const u8 = if (props) |p| p.object.keys() else &.{};
    const raw = try namedArgs(ctx, c, names);
    var out: std.ArrayList(Field) = .empty;
    for (raw) |f| {
        if (f.value == .null and !isRequired(params_schema, f.key)) continue;
        try out.append(ctx.arena, f);
    }
    return out.items;
}

fn isRequired(params_schema: std.json.Value, key: []const u8) bool {
    const req = if (params_schema == .object) params_schema.object.get("required") else null;
    const list = req orelse return false;
    if (list != .array) return false;
    for (list.array.items) |r| if (r == .string and std.mem.eql(u8, r.string, key)) return true;
    return false;
}

/// A required argument that is null with no default (an unset `$variable`): the call is
/// null with no error.
fn missesRequired(args: []const Field, params_schema: std.json.Value) bool {
    const req = if (params_schema == .object) params_schema.object.get("required") else null;
    const list = req orelse return false;
    if (list != .array) return false;
    const props = library.objectField(params_schema, "properties");
    for (list.array.items) |r| {
        if (r != .string) continue;
        if (argOf(args, r.string) != .null) continue;
        const sub = if (props) |p| p.object.get(r.string) else null;
        if (library.schemaDefault(sub) == null) return true;
    }
    return false;
}

/// Checks a value against a schema at run time; problems go to the error sink.
/// `strict` turns any reported problem into invalid.
fn checkValue(ctx: *const Context, v: Value, s: std.json.Value, name: []const u8, path: []const u8, strict: bool) Allocator.Error!?Value {
    var list: std.ArrayList(errors.Error) = .empty;
    var r: schema.Reporter = .{ .arena = ctx.arena, .list = &list };
    const checked = try schema.validate(&r, v, s, name, path);
    for (list.items) |e| try ctx.reportError("@{s}: {s}", .{ name, e.message });
    if (strict and list.items.len > 0) return null;
    return checked;
}

fn callFunction(ctx: *const Context, f: *const library.Function, c: ast.Comp) Allocator.Error!Value {
    const raw = try callArgs(ctx, c, f.params_schema);
    if (missesRequired(raw, f.params_schema)) return .null;
    const checked = (try checkValue(ctx, .{ .object = raw }, f.params_schema, f.name, "", false)) orelse return .null;
    const impl = f.impl orelse {
        try ctx.reportError("@{s} has no implementation in this client", .{f.name});
        return .null;
    };
    const result = impl.call(impl.context, ctx.arena, if (checked == .object) checked.object else raw) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try ctx.reportError("@{s} threw: {s}", .{ f.name, @errorName(err) });
        return .null;
    };
    const returns = f.returns orelse return result;
    return (try checkValue(ctx, result, returns, f.name, "/returns", false)) orelse .null;
}

/// A custom action is a one-action plan; any invalid argument makes it an empty plan,
/// even an optional one with a default.
fn customAction(ctx: *const Context, act: *const library.Action, c: ast.Comp) Allocator.Error!*const ActionPlan {
    const raw = try callArgs(ctx, c, act.params_schema);
    if (missesRequired(raw, act.params_schema)) return onePlan(ctx.arena, null);
    const checked = (try checkValue(ctx, .{ .object = raw }, act.params_schema, act.name, "", true)) orelse return onePlan(ctx.arena, null);
    return onePlan(ctx.arena, .{ .custom = .{ .name = act.name, .params = if (checked == .object) checked.object else raw } });
}

// ─── Render trees ───────────────────────────────────────────────────────────

/// Collects runtime errors for one element's props.
const PropErrors = struct {
    ctx: *const Context,
    list: ?*std.ArrayList(errors.Error),
    element: *const Element,
    prop: []const u8 = "",

    fn report(ptr: *anyopaque, message: []const u8) void {
        const self: *PropErrors = @ptrCast(@alignCast(ptr));
        const list = self.list orelse return;
        const a = self.ctx.arena;
        const full = std.fmt.allocPrint(a, "Evaluating prop \"{s}\" on {s} failed: {s}", .{ self.prop, self.element.type_name, message }) catch return;
        list.append(a, .{
            .source = .runtime,
            .code = .runtime_error,
            .component = self.element.type_name,
            .statement_id = self.element.statement_id,
            .message = full,
            .hint = std.fmt.allocPrint(a, "Check the expression used for prop \"{s}\"", .{self.prop}) catch null,
        }) catch {};
    }
};

/// Evaluates every prop of a materialized element, recursively: the tree a renderer
/// draws. Runtime errors go to `errs` when given.
pub fn evaluateElement(ctx: *const Context, el: *Element, errs: ?*std.ArrayList(errors.Error)) Allocator.Error!*Element {
    return evaluateElementWith(ctx, el, errs);
}

fn evaluateElementWith(ctx: *const Context, el: *Element, errs: ?*std.ArrayList(errors.Error)) Allocator.Error!*Element {
    if (!el.has_dynamic) return el;
    if (ctx.depth >= Context.max_depth) {
        if (errs) |list| try list.append(ctx.arena, .{
            .source = .runtime,
            .code = .runtime_error,
            .component = el.type_name,
            .statement_id = el.statement_id,
            .message = "Components are nested too deeply; a value refers to itself",
        });
        const stopped = try ctx.arena.create(Element);
        stopped.* = .{ .type_name = el.type_name, .props = &.{}, .statement_id = el.statement_id, .has_dynamic = false };
        return stopped;
    }
    const comp = ctx.lib.component(el.type_name);
    var sink: PropErrors = .{ .ctx = ctx, .list = errs, .element = el };
    var child = ctx.*;
    child.depth += 1;
    if (errs != null) child.on_error = .{ .ptr = &sink, .report = PropErrors.report };
    const props = try ctx.arena.alloc(Field, el.props.len);
    for (el.props, props) |p, *out| {
        sink.prop = p.key;
        const bindable = if (comp) |cd| cd.isBindable(p.key) else false;
        out.* = .{ .key = p.key, .value = try evaluateProp(&child, p.value, bindable, errs) };
    }
    const result = try ctx.arena.create(Element);
    result.* = el.*;
    result.props = props;
    result.has_dynamic = false;
    return result;
}

fn evaluateProp(ctx: *const Context, v: Value, bindable: bool, errs: ?*std.ArrayList(errors.Error)) Allocator.Error!Value {
    switch (v) {
        .null, .boolean, .number, .plan => return v,
        .string => return v,
        .binding => |b| return if (bindable) v else ctx.getState(b.target),
        .expr => |node| {
            if (node.* == .state_ref and bindable) return .{ .binding = .{ .target = node.state_ref, .expr = &value_ref } };
            const result = try evaluate(ctx, node);
            return switch (result) {
                .element => |e| .{ .element = try evaluateElementWith(ctx, e, errs) },
                .array => |items| blk: {
                    const out = try ctx.arena.alloc(Value, items.len);
                    for (items, out) |item, *o| o.* = if (item == .element) .{ .element = try evaluateElementWith(ctx, item.element, errs) } else item;
                    break :blk .{ .array = out };
                },
                .binding => |b| if (bindable) result else ctx.getState(b.target),
                else => result,
            };
        },
        .array => |items| {
            const out = try ctx.arena.alloc(Value, items.len);
            for (items, out) |item, *o| o.* = try evaluateProp(ctx, item, bindable, errs);
            return .{ .array = out };
        },
        .element => |e| return .{ .element = try evaluateElementWith(ctx, e, errs) },
        .object => |fields| {
            var nested = false;
            for (fields) |f| {
                if (f.value.isObjectLike()) nested = true;
            }
            if (!nested) return v;
            const out = try ctx.arena.alloc(Field, fields.len);
            for (fields, out) |f, *o| o.* = .{ .key = f.key, .value = try evaluateProp(ctx, f.value, bindable, errs) };
            return .{ .object = out };
        },
    }
}

/// The page a renderer draws: the evaluated entry. `root` is the materialized entry;
/// `root_expression` an entry that picks its component at run time (`$dark ? A : B`).
/// An expression that gives no component reports a runtime `no-root` and renders nothing.
pub fn evaluateRoot(
    ctx: *const Context,
    root: ?*Element,
    root_expression: ?*const Node,
    errs: ?*std.ArrayList(errors.Error),
) Allocator.Error!?*Element {
    if (root) |r| return try evaluateElement(ctx, r, errs);
    const node = root_expression orelse return null;
    const v = try evaluate(ctx, node);
    if (v == .element) return try evaluateElement(ctx, v.element, errs);
    if (errs) |list| try list.append(ctx.arena, .{
        .source = .runtime,
        .code = .no_root,
        .statement_id = "root",
        .message = "root does not evaluate to a component",
    });
    return null;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;
const expr_parser = @import("expr.zig");

fn evalSource(a: Allocator, lib: *const Library, src: []const u8) !Value {
    const node = try expr_parser.parseSource(a, src);
    const ctx: Context = .{ .arena = a, .lib = lib };
    return evaluate(&ctx, node);
}

fn expectJson(lib: *const Library, expected: []const u8, src: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try evalSource(arena.allocator(), lib, src);
    try testing.expectEqualStrings(expected, try v.toJson(arena.allocator()));
}

test "operators coerce like the spec" {
    var lib = try Library.fromSpecJson(testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    try expectJson(&lib, "[10,0,2,1,\"a\",true,true,false]", "[\"5\" * 2, \"abc\" * 2, true + 1, null + 1, \"a\" + null, 5 == \"5\", \"\" == 0, null == 0]");
    try expectJson(&lib, "[0,0,\"a1\",\"3x\",\"fallback\",0,true,-3,true]", "[7 / 0, 7 % 0, \"a\" + 1, 1 + 2 + \"x\", null || \"fallback\", 0 && \"no\", !0, -\"3\", 3 >= \"3\"]");
}

test "member access, pluck, and indexing" {
    var lib = try Library.fromSpecJson(testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    try expectJson(&lib, "[\"a\",\"b\"]", "[{name: \"a\"}, {name: \"b\"}].name");
    try expectJson(&lib, "[1,null]", "[{n: 1}, {}].n");
    try expectJson(&lib, "2", "[1, 2].length");
    try expectJson(&lib, "3", "[[1, 2], [3, 4]][1][0]");
    try expectJson(&lib, "\"zero\"", "{0: \"zero\"}.0");
    try expectJson(&lib, "null", "null.x");
}

test "built-in functions" {
    var lib = try Library.fromSpecJson(testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    try expectJson(&lib, "[\"a\",\"b\",\"B\",\"é\",\"Z\"]", "@Sort([\"b\", \"B\", \"a\", \"é\", \"Z\"], \"\")");
    try expectJson(&lib, "[\"9\",\"10\",\"100\"]", "@Sort([\"10\", \"9\", \"100\"], \"\")");
    try expectJson(&lib, "[{\"n\":3},{\"n\":2},{\"n\":1}]", "@Sort([{n: 1}, {n: 3}, {n: 2}], \"n\", \"desc\")");
    try expectJson(&lib, "1", "@Count(@Filter([{s: \"open\"}, {s: \"done\"}], \"s\", \"==\", \"open\"))");
    try expectJson(&lib, "[1.23,4]", "@Round([1.234, 3.999], 2)");
    try expectJson(&lib, "2.5", "@Avg([2, 3])");
    try expectJson(&lib, "6", "@Sum([1, \"2\", 3])");
    try expectJson(&lib, "[2,4]", "@Each([1, 2], \"x\", x * 2)");
    try expectJson(&lib, "null", "@First([])");
}

test "actions evaluate to plans" {
    var lib = try Library.fromSpecJson(testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    try expectJson(&lib, "{\"actions\":[{\"action\":\"ToAssistant\",\"args\":[\"Hi\"]}]}", "@ToAssistant(\"Hi\")");
    try expectJson(&lib, "{\"actions\":[{\"action\":\"Set\",\"args\":[\"$a\"]},{\"action\":\"OpenUrl\",\"args\":[\"x\"]}]}", "Action([@Set($a, 1), @OpenUrl(\"x\")])");
    try expectJson(&lib, "{\"actions\":[]}", "@Run(nothing)");
}

test "distinct empty arrays and objects are not loosely equal" {
    var lib = try Library.fromSpecJson(testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    try expectJson(&lib, "[false,true,false]", "[{} == {}, {} != {}, [] == []]");
}
