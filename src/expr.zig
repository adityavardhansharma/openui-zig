//! A Pratt parser for OpenUI Lang expressions (language.md, sections 1.5 and 1.6).
//!
//! Like the lexer, it never fails: an unexpected token becomes `null` and parsing goes
//! on, so a half-written statement still yields a tree. Nesting deeper than
//! `max_depth` also reads as `null`, so hostile input cannot exhaust the stack.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const lexer = @import("lexer.zig");
const Node = ast.Node;
const Token = lexer.Token;

pub const max_depth = 256;

const prec_ternary = 1;
const prec_unary = 8;

const Parser = struct {
    arena: Allocator,
    tokens: []const Token,
    pos: usize = 0,
    depth: u32 = 0,

    fn cur(p: *const Parser) Token {
        return if (p.pos < p.tokens.len) p.tokens[p.pos] else .{ .tag = .eof };
    }

    fn peekTag(p: *const Parser, offset: usize) lexer.Tag {
        const i = p.pos + offset;
        return if (i < p.tokens.len) p.tokens[i].tag else .eof;
    }

    fn adv(p: *Parser) Token {
        const t = p.cur();
        p.pos += 1;
        return t;
    }

    fn eat(p: *Parser, tag: lexer.Tag) void {
        if (p.cur().tag == tag) p.pos += 1;
    }

    fn new(p: *Parser, node: Node) Allocator.Error!*const Node {
        const n = try p.arena.create(Node);
        n.* = node;
        return n;
    }

    fn infixPrecedence(tag: lexer.Tag) u8 {
        return switch (tag) {
            .question => prec_ternary,
            .@"or" => 2,
            .@"and" => 3,
            .eq_eq, .not_eq => 4,
            .greater, .less, .greater_eq, .less_eq => 5,
            .plus, .minus => 6,
            .star, .slash, .percent => 7,
            .dot, .l_brack => 9,
            else => 0,
        };
    }

    fn binaryOp(tag: lexer.Tag) ?ast.BinaryOp {
        return switch (tag) {
            .plus => .add,
            .minus => .sub,
            .star => .mul,
            .slash => .div,
            .percent => .mod,
            .eq_eq => .eq,
            .not_eq => .neq,
            .greater => .gt,
            .less => .lt,
            .greater_eq => .ge,
            .less_eq => .le,
            .@"and" => .@"and",
            .@"or" => .@"or",
            else => null,
        };
    }

    fn expr(p: *Parser, min_prec: u8) Allocator.Error!*const Node {
        if (p.depth >= max_depth) {
            _ = p.adv();
            return p.new(.null);
        }
        p.depth += 1;
        defer p.depth -= 1;
        var left = try p.prefix();
        while (infixPrecedence(p.cur().tag) > min_prec) left = try p.infix(left);
        return left;
    }

    fn prefix(p: *Parser) Allocator.Error!*const Node {
        const tok = p.cur();
        switch (tok.tag) {
            .str => {
                _ = p.adv();
                return p.new(.{ .str = tok.text });
            },
            .num => {
                _ = p.adv();
                return p.new(.{ .num = tok.num });
            },
            .kw_true, .kw_false => {
                _ = p.adv();
                return p.new(.{ .boolean = tok.tag == .kw_true });
            },
            .kw_null => {
                _ = p.adv();
                return p.new(.null);
            },
            .l_brack => return p.array(),
            .l_brace => return p.object(),
            .state_var => {
                _ = p.adv();
                if (p.cur().tag == .equals) {
                    _ = p.adv();
                    return p.new(.{ .assign = .{ .target = tok.text, .value = try p.expr(0) } });
                }
                return p.new(.{ .state_ref = tok.text });
            },
            .type_name => {
                // Built-ins need `@`; only `Action` works bare.
                if (p.peekTag(1) == .l_paren and (!builtins.isBuiltin(tok.text) or std.mem.eql(u8, tok.text, "Action")))
                    return p.call(false);
                _ = p.adv();
                return p.new(.{ .ref = tok.text });
            },
            .builtin_call => {
                if (p.peekTag(1) == .l_paren) return p.call(!builtins.isBuiltin(tok.text));
                _ = p.adv();
                return p.new(.{ .ref = tok.text });
            },
            .ident => {
                _ = p.adv();
                return p.new(.{ .ref = tok.text });
            },
            .not, .minus => {
                _ = p.adv();
                const op: ast.UnaryOp = if (tok.tag == .not) .not else .neg;
                return p.new(.{ .unary = .{ .op = op, .operand = try p.expr(prec_unary) } });
            },
            .l_paren => {
                _ = p.adv();
                const inner = try p.expr(0);
                p.eat(.r_paren);
                return inner;
            },
            else => {
                _ = p.adv();
                return p.new(.null);
            },
        }
    }

    fn infix(p: *Parser, left: *const Node) Allocator.Error!*const Node {
        const tok = p.adv();
        if (binaryOp(tok.tag)) |op| {
            const right = try p.expr(op.precedence());
            return p.new(.{ .binary = .{ .op = op, .left = left, .right = right } });
        }
        switch (tok.tag) {
            .question => {
                const then = try p.expr(0);
                p.eat(.colon);
                const otherwise = try p.expr(0);
                return p.new(.{ .ternary = .{ .cond = left, .then = then, .@"else" = otherwise } });
            },
            .dot => {
                const f = p.adv();
                const field: []const u8 = switch (f.tag) {
                    .ident, .type_name, .str => f.text,
                    .num => try numberKey(p.arena, f.num),
                    .state_var => f.text[1..],
                    else => "?",
                };
                return p.new(.{ .member = .{ .obj = left, .field = field } });
            },
            .l_brack => {
                const index = try p.expr(0);
                p.eat(.r_brack);
                return p.new(.{ .index = .{ .obj = left, .index = index } });
            },
            else => unreachable, // infixPrecedence admits only the tags above
        }
    }

    fn call(p: *Parser, is_fn: bool) Allocator.Error!*const Node {
        const name = p.adv().text;
        p.eat(.l_paren);
        var args: std.ArrayList(*const Node) = .empty;
        while (p.cur().tag != .r_paren and p.cur().tag != .eof) {
            try args.append(p.arena, try p.expr(0));
            if (p.cur().tag == .comma) _ = p.adv();
        }
        p.eat(.r_paren);
        return p.new(.{ .comp = .{ .name = name, .args = args.items, .is_fn = is_fn } });
    }

    fn array(p: *Parser) Allocator.Error!*const Node {
        _ = p.adv();
        var els: std.ArrayList(*const Node) = .empty;
        while (p.cur().tag != .r_brack and p.cur().tag != .eof) {
            try els.append(p.arena, try p.expr(0));
            if (p.cur().tag == .comma) _ = p.adv();
        }
        p.eat(.r_brack);
        return p.new(.{ .arr = els.items });
    }

    fn object(p: *Parser) Allocator.Error!*const Node {
        _ = p.adv();
        var entries: std.ArrayList(ast.Entry) = .empty;
        while (p.cur().tag != .r_brace and p.cur().tag != .eof) {
            const k = p.adv();
            const key: []const u8 = switch (k.tag) {
                .ident, .type_name, .str => k.text,
                .num => try numberKey(p.arena, k.num),
                .state_var => k.text[1..],
                else => "?",
            };
            p.eat(.colon);
            try entries.append(p.arena, .{ .key = key, .value = try p.expr(0) });
            if (p.cur().tag == .comma) _ = p.adv();
        }
        p.eat(.r_brace);
        return p.new(.{ .obj = entries.items });
    }
};

/// A number used as a key or field is its JavaScript string form: `2` is `"2"`.
fn numberKey(arena: Allocator, x: f64) Allocator.Error![]const u8 {
    var buf: [32]u8 = undefined;
    return arena.dupe(u8, @import("ecma.zig").numberToString(&buf, x));
}

/// Parses one statement's right-hand side.
pub fn parse(arena: Allocator, tokens: []const Token) Allocator.Error!*const Node {
    var p: Parser = .{ .arena = arena, .tokens = tokens };
    return p.expr(0);
}

/// Tokenizes and parses an expression. For tests and tools.
pub fn parseSource(arena: Allocator, src: []const u8) Allocator.Error!*const Node {
    const tokens = try lexer.tokenize(arena, src);
    return parse(arena, tokens[0 .. tokens.len - 1]);
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

fn render(node: *const Node, w: *std.Io.Writer) !void {
    switch (node.*) {
        .num => |x| try w.print("{d}", .{x}),
        .str => |s| try w.print("\"{s}\"", .{s}),
        .boolean => |b| try w.print("{}", .{b}),
        .null => try w.writeAll("null"),
        .ref, .state_ref => |s| try w.writeAll(s),
        .binary => |b| {
            try w.writeByte('(');
            try render(b.left, w);
            try w.print(" {s} ", .{b.op.symbol()});
            try render(b.right, w);
            try w.writeByte(')');
        },
        .unary => |u| {
            try w.writeAll(u.op.symbol());
            try render(u.operand, w);
        },
        .ternary => |t| {
            try w.writeByte('(');
            try render(t.cond, w);
            try w.writeAll(" ? ");
            try render(t.then, w);
            try w.writeAll(" : ");
            try render(t.@"else", w);
            try w.writeByte(')');
        },
        .member => |m| {
            try render(m.obj, w);
            try w.print(".{s}", .{m.field});
        },
        .index => |ix| {
            try render(ix.obj, w);
            try w.writeByte('[');
            try render(ix.index, w);
            try w.writeByte(']');
        },
        .comp => |c| {
            try w.print("{s}{s}(", .{ if (c.is_fn) "@" else "", c.name });
            for (c.args, 0..) |a, i| {
                if (i > 0) try w.writeAll(", ");
                try render(a, w);
            }
            try w.writeByte(')');
        },
        .arr => |els| {
            try w.writeByte('[');
            for (els, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try render(e, w);
            }
            try w.writeByte(']');
        },
        .obj => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |e, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{s}: ", .{e.key});
                try render(e.value, w);
            }
            try w.writeByte('}');
        },
        .assign => |a| {
            try w.print("{s} = ", .{a.target});
            try render(a.value, w);
        },
        .ph, .runtime_ref => try w.writeAll("?"),
    }
}

fn expectParse(expected: []const u8, src: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const node = try parseSource(arena.allocator(), src);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(node, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "precedence and associativity" {
    try expectParse("((1 + (2 * 3)) - (4 / 2))", "1 + 2 * 3 - 4 / 2");
    try expectParse("((10 - 2) - 3)", "10 - 2 - 3");
    try expectParse("((2 > 1) == true)", "2 > 1 == true");
    try expectParse("(1 || (2 && 0))", "1 || 2 && 0");
    try expectParse("(!!\"x\" && \"ok\")", "!!\"x\" && \"ok\"");
    try expectParse("((1 + 2) * 3)", "(1 + 2) * 3");
    try expectParse("(a ? b : (c ? d : e))", "a ? b : c ? d : e");
    try expectParse("-a.b", "-a.b"); // the negation applies to `a.b`, member access binds tighter
    try expectParse("(-a + b)", "-a + b");
}

test "calls, member access, and indexing" {
    try expectParse("Stack([a, b])", "Stack([a, b])");
    try expectParse("@Upper(\"x\")", "@Upper(\"x\")");
    try expectParse("Count", "Count(x)"); // built-ins need `@`: the arguments are lost
    try expectParse("Action([])", "Action([])");
    try expectParse("m[1][0]", "m[1][0]");
    try expectParse("o.0", "o.0");
    try expectParse("m.0.1", "m.0.1");
    try expectParse("{name: \"x\", 2: 1, s: 3, Card: 4}", "{name: \"x\", 2: 1, $s: 3, Card: 4}");
    try expectParse("Text(\"a\", 1)", "Text(\"a\" 1,)");
}

test "binding assignment inside an expression" {
    try expectParse("$v = ($v + 1)", "$v = $v + 1");
}

test "pathological nesting is cut off instead of overflowing the stack" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const depth = 5000;
    const src = try a.alloc(u8, depth * 2 + 1);
    @memset(src[0..depth], '[');
    src[depth] = '1';
    @memset(src[depth + 1 ..], ']');
    _ = try parseSource(a, src);
}
