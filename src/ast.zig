//! The expression tree of OpenUI Lang (language.md, sections 1.5 and 1.6).
//!
//! Nodes are immutable once built and live in an arena owned by whoever parsed them.
//! Later passes (materialization, `@Each` substitution) build new nodes instead of
//! editing old ones, so a completed statement can be shared between parses.

const std = @import("std");

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    neq,
    gt,
    lt,
    ge,
    le,
    @"and",
    @"or",

    pub fn symbol(op: BinaryOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .eq => "==",
            .neq => "!=",
            .gt => ">",
            .lt => "<",
            .ge => ">=",
            .le => "<=",
            .@"and" => "&&",
            .@"or" => "||",
        };
    }

    /// Binding power, lowest first (section 1.5): ternary is 1, member access 9.
    pub fn precedence(op: BinaryOp) u8 {
        return switch (op) {
            .@"or" => 2,
            .@"and" => 3,
            .eq, .neq => 4,
            .gt, .lt, .ge, .le => 5,
            .add, .sub => 6,
            .mul, .div, .mod => 7,
        };
    }
};

pub const UnaryOp = enum {
    not,
    neg,

    pub fn symbol(op: UnaryOp) []const u8 {
        return if (op == .not) "!" else "-";
    }
};

pub const RefKind = enum { query, mutation };

/// A positional argument bound to its parameter name.
pub const NamedArg = struct {
    name: []const u8,
    node: *const Node,
};

pub const Entry = struct {
    key: []const u8,
    value: *const Node,
};

pub const Comp = struct {
    /// Component, built-in, function, action, or reserved call name (without `@`).
    name: []const u8,
    args: []const *const Node,
    /// Arguments named by the library's parameters, set during materialization.
    mapped: ?[]const NamedArg = null,
    /// An `@Name(...)` call whose name is not a built-in: a library function or action.
    is_fn: bool = false,

    pub fn arg(c: Comp, name: []const u8) ?*const Node {
        const mapped = c.mapped orelse return null;
        for (mapped) |m| if (std.mem.eql(u8, m.name, name)) return m.node;
        return null;
    }
};

pub const Node = union(enum) {
    comp: Comp,
    str: []const u8,
    num: f64,
    boolean: bool,
    null,
    arr: []const *const Node,
    obj: []const Entry,
    /// A reference to a statement (or an `@Each` loop variable).
    ref: []const u8,
    /// A reference that could not be resolved; evaluates to null.
    ph: []const u8,
    /// `$name`, including the `$`.
    state_ref: []const u8,
    /// A reference to a Query or Mutation statement, resolved by the runtime.
    runtime_ref: struct { name: []const u8, kind: RefKind },
    binary: struct { op: BinaryOp, left: *const Node, right: *const Node },
    unary: struct { op: UnaryOp, operand: *const Node },
    ternary: struct { cond: *const Node, then: *const Node, @"else": *const Node },
    member: struct { obj: *const Node, field: []const u8 },
    index: struct { obj: *const Node, index: *const Node },
    /// `$name = expr` inside an expression: a binding assignment.
    assign: struct { target: []const u8, value: *const Node },

    pub const null_node: Node = .null;

    /// Calls `visitor.visit(node)` on `node` and every node below it, parents first.
    pub fn walk(node: *const Node, visitor: anytype) void {
        visitor.visit(node);
        switch (node.*) {
            .comp => |c| {
                for (c.args) |a| walk(a, visitor);
                if (c.mapped) |m| for (m) |a| walk(a.node, visitor);
            },
            .arr => |els| for (els) |e| walk(e, visitor),
            .obj => |entries| for (entries) |e| walk(e.value, visitor),
            .binary => |b| {
                walk(b.left, visitor);
                walk(b.right, visitor);
            },
            .unary => |u| walk(u.operand, visitor),
            .ternary => |t| {
                walk(t.cond, visitor);
                walk(t.then, visitor);
                walk(t.@"else", visitor);
            },
            .member => |m| walk(m.obj, visitor),
            .index => |ix| {
                walk(ix.obj, visitor);
                walk(ix.index, visitor);
            },
            .assign => |a| walk(a.value, visitor),
            .str, .num, .boolean, .null, .ref, .ph, .state_ref, .runtime_ref => {},
        }
    }

    /// True for a literal tree (strings, numbers, booleans, null, and arrays and
    /// objects of them): a value known when parsing.
    pub fn isLiteral(node: *const Node) bool {
        return switch (node.*) {
            .str, .num, .boolean, .null => true,
            .arr => |els| for (els) |e| {
                if (!e.isLiteral()) break false;
            } else true,
            .obj => |entries| for (entries) |e| {
                if (!e.value.isLiteral()) break false;
            } else true,
            else => false,
        };
    }

    /// True for the nodes the runtime evaluates (they survive materialization as AST).
    pub fn isRuntimeExpr(node: *const Node) bool {
        return switch (node.*) {
            .state_ref, .runtime_ref, .binary, .unary, .ternary, .member, .index, .assign => true,
            else => false,
        };
    }
};
