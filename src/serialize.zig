//! Serialization of a rendered tree back to OpenUI Lang (language.md, section 9.2).
//!
//! The entry statement comes first; every other named component becomes its own
//! statement, children before parents. Props are written by position in schema order,
//! with trailing nulls of optional props trimmed. State declarations come last. The
//! output parses back to an equal tree, so a host can store, diff, or edit it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const ecma = @import("ecma.zig");
const library = @import("library.zig");
const value_mod = @import("value.zig");
const Node = ast.Node;
const Value = value_mod.Value;
const Field = value_mod.Field;
const Element = value_mod.Element;
const Library = library.Library;
const Writer = std.Io.Writer;
const Error = Writer.Error;

fn isName(k: []const u8) bool {
    if (k.len == 0 or !(std.ascii.isAlphabetic(k[0]) or k[0] == '_' or k[0] == '$')) return false;
    for (k) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return false;
    return true;
}

fn writeString(w: *Writer, s: []const u8) Error!void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn writeKey(w: *Writer, k: []const u8) Error!void {
    if (isName(k)) try w.writeAll(k) else try writeString(w, k);
}

/// Binding power of a node when it appears as an operand.
fn precedenceOf(node: *const Node) u8 {
    return switch (node.*) {
        .ternary => 1,
        .binary => |b| b.op.precedence(),
        .unary => 8,
        else => 10,
    };
}

fn operand(w: *Writer, lib: *const Library, node: *const Node, min: u8) Error!void {
    if (precedenceOf(node) < min) {
        try w.writeByte('(');
        try writeNode(w, lib, node);
        try w.writeByte(')');
    } else try writeNode(w, lib, node);
}

/// Writes an expression tree as source. Parentheses are added where parsing back would
/// change the grouping (`a - (b - c)`, `-(a + b)`).
pub fn writeNode(w: *Writer, lib: *const Library, node: *const Node) Error!void {
    switch (node.*) {
        .str => |s| try writeString(w, s),
        .num => |x| try ecma.formatNumber(w, x),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
        .ph, .ref, .state_ref => |n| try w.writeAll(n),
        .runtime_ref => |r| try w.writeAll(r.name),
        .arr => |els| {
            try w.writeByte('[');
            for (els, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNode(w, lib, e);
            }
            try w.writeByte(']');
        },
        .obj => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try writeKey(w, e.key);
                try w.writeAll(": ");
                try writeNode(w, lib, e.value);
            }
            try w.writeByte('}');
        },
        .binary => |b| {
            // Left-associative: an operand on the right that binds no tighter needs parens.
            const prec = b.op.precedence();
            try operand(w, lib, b.left, prec);
            try w.print(" {s} ", .{b.op.symbol()});
            try operand(w, lib, b.right, prec + 1);
        },
        .unary => |u| {
            try w.writeAll(u.op.symbol());
            try operand(w, lib, u.operand, 8);
        },
        .ternary => |t| {
            try operand(w, lib, t.cond, 2);
            try w.writeAll(" ? ");
            try operand(w, lib, t.then, 2);
            try w.writeAll(" : ");
            try operand(w, lib, t.@"else", 2);
        },
        .member => |m| {
            try operand(w, lib, m.obj, 9);
            try w.writeByte('.');
            try w.writeAll(m.field);
        },
        .index => |ix| {
            try operand(w, lib, ix.obj, 9);
            try w.writeByte('[');
            try writeNode(w, lib, ix.index);
            try w.writeByte(']');
        },
        .assign => |a| {
            try w.print("{s} = ", .{a.target});
            try writeNode(w, lib, a.value);
        },
        .comp => |c| {
            // Built-ins, functions, and actions are written with `@` (except `Action`).
            const call = lib.call(c.name) != null and !std.mem.eql(u8, c.name, "Action");
            if (call) try w.writeByte('@');
            try w.writeAll(c.name);
            try w.writeByte('(');
            for (c.args, 0..) |arg, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNode(w, lib, arg);
            }
            try w.writeByte(')');
        },
    }
}

const Collector = struct {
    a: Allocator,
    lib: *const Library,
    names: std.StringHashMapUnmanaged(void) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
};

fn writeStep(w: *Writer, col: *Collector, s: value_mod.Step) Error!void {
    switch (s) {
        .to_assistant => |t| {
            try w.writeAll("@ToAssistant(");
            try writeString(w, t.message);
            if (t.context) |c| {
                try w.writeAll(", ");
                try writeValue(w, col, c);
            }
            try w.writeByte(')');
        },
        .open_url => |o| {
            try w.writeAll("@OpenUrl(");
            try writeString(w, o.url);
            try w.writeByte(')');
        },
        .set => |st| {
            try w.print("@Set({s}, ", .{st.target});
            try writeNode(w, col.lib, st.value);
            try w.writeByte(')');
        },
        .reset => |r| {
            try w.writeAll("@Reset(");
            for (r.targets, 0..) |t, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(t);
            }
            try w.writeByte(')');
        },
        .run => |r| try w.print("@Run({s})", .{r.statement_id}),
        .custom => |c| {
            try w.print("@{s}(", .{c.name});
            for (c.params, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, col, f.value);
            }
            try w.writeByte(')');
        },
    }
}

fn writeValue(w: *Writer, col: *Collector, v: Value) Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .number => |x| try ecma.formatNumber(w, x),
        .string => |s| try writeString(w, s),
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, col, item);
            }
            try w.writeByte(']');
        },
        .object => |fields| {
            try w.writeByte('{');
            for (fields, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try writeKey(w, f.key);
                try w.writeAll(": ");
                try writeValue(w, col, f.value);
            }
            try w.writeByte('}');
        },
        .element => |e| try writeElementValue(w, col, e),
        .plan => |p| {
            if (p.steps.len == 1) return writeStep(w, col, p.steps[0]);
            try w.writeAll("Action([");
            for (p.steps, 0..) |s, i| {
                if (i > 0) try w.writeAll(", ");
                try writeStep(w, col, s);
            }
            try w.writeAll("])");
        },
        .binding => |b| try w.writeAll(b.target),
        .expr => |node| try writeNode(w, col.lib, node),
    }
}

/// A named element becomes its own statement (children first) and is written as a
/// reference; an unnamed one is written inline.
fn writeElementValue(w: *Writer, col: *Collector, e: *const Element) Error!void {
    const id = e.statement_id orelse return writeElementExpr(w, col, e);
    if (!col.names.contains(id)) {
        col.names.put(col.a, id, {}) catch return error.WriteFailed;
        var aw: Writer.Allocating = .init(col.a);
        try aw.writer.print("{s} = ", .{id});
        try writeElementExpr(&aw.writer, col, e);
        col.lines.append(col.a, aw.written()) catch return error.WriteFailed;
    }
    try w.writeAll(id);
}

fn writeElementExpr(w: *Writer, col: *Collector, e: *const Element) Error!void {
    try w.writeAll(e.type_name);
    try w.writeByte('(');
    const comp = col.lib.component(e.type_name) orelse {
        for (e.props, 0..) |f, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, col, f.value);
        }
        return w.writeByte(')');
    };
    // Positional, in schema order; trailing nulls of optional props are trimmed.
    var last: usize = 0;
    for (comp.params, 0..) |p, i| {
        const v = e.prop(p.name) orelse Value.null;
        if (v != .null or p.required) last = i + 1;
    }
    for (comp.params[0..last], 0..) |p, i| {
        if (i > 0) try w.writeAll(", ");
        try writeValue(w, col, e.prop(p.name) orelse .null);
    }
    try w.writeByte(')');
}

/// Writes `tree` as a program. `state` adds `$name = value` declarations (null ones are
/// left out, as auto-declared).
pub fn write(w: *Writer, a: Allocator, lib: *const Library, tree: *const Element, state: []const Field) Error!void {
    var col: Collector = .{ .a = a, .lib = lib };
    const root_id = tree.statement_id orelse "root";
    col.names.put(a, root_id, {}) catch return error.WriteFailed;
    var aw: Writer.Allocating = .init(a);
    try writeElementExpr(&aw.writer, &col, tree);
    try w.print("{s} = {s}", .{ root_id, aw.written() });
    for (col.lines.items) |line| try w.print("\n{s}", .{line});
    for (state) |f| {
        if (f.value == .null) continue;
        try w.print("\n{s} = ", .{f.key});
        try writeValue(w, &col, f.value);
    }
}

/// `write` into a new string.
pub fn serialize(a: Allocator, lib: *const Library, tree: *const Element, state: []const Field) Allocator.Error![]const u8 {
    var aw: Writer.Allocating = .init(a);
    write(&aw.writer, a, lib, tree, state) catch return error.OutOfMemory;
    return aw.written();
}

test "expressions keep their grouping" {
    var lib = try Library.fromSpecJson(std.testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expr = @import("expr.zig");
    for ([_][]const u8{ "a - (b - c)", "-(a + b)", "(a ? b : c) ? d : e", "@Count(xs) + 1", "{name: \"x\", \"two words\": 2}", "m[0].name" }) |src| {
        var aw: Writer.Allocating = .init(a);
        try writeNode(&aw.writer, &lib, try expr.parseSource(a, src));
        try std.testing.expectEqualStrings(src, aw.written());
    }
}
