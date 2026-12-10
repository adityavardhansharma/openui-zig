//! Statement boundaries (language.md, section 1.4) and implicit closing of a pending
//! statement (section 4, rule 2).
//!
//! The batch parser, the streaming parser, and the edit merge all split with `split`,
//! so they agree on every boundary byte for byte.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer = @import("lexer.zig");
const Token = lexer.Token;

pub const RawStatement = struct {
    /// The statement name; `$name` keeps its `$`.
    id: []const u8,
    /// `.state_var` for `$name = ...`, else `.ident` or `.type_name`.
    id_tag: lexer.Tag,
    /// The expression tokens, without the newlines inside brackets or ternaries.
    tokens: []const Token,
    /// Source offsets: `start` at the name, `end` at the newline (or EOF) ending it.
    start: u32,
    end: u32,
};

/// Splits a token stream into `name = expression` statements. Lines without that shape
/// are skipped. A newline ends a statement at bracket depth zero unless a ternary is
/// open or the next line starts with `?`.
pub fn split(arena: Allocator, tokens: []const Token) Allocator.Error![]RawStatement {
    var stmts: std.ArrayList(RawStatement) = .empty;
    var pos: usize = 0;
    const skipLine = struct {
        fn f(toks: []const Token, p: *usize) void {
            while (p.* < toks.len and toks[p.*].tag != .newline and toks[p.*].tag != .eof) p.* += 1;
        }
    }.f;

    while (pos < tokens.len) {
        while (pos < tokens.len and tokens[pos].tag == .newline) pos += 1;
        if (pos >= tokens.len or tokens[pos].tag == .eof) break;

        const name = tokens[pos];
        if (name.tag != .ident and name.tag != .type_name and name.tag != .state_var) {
            skipLine(tokens, &pos);
            continue;
        }
        pos += 1;
        if (pos >= tokens.len or tokens[pos].tag != .equals) {
            skipLine(tokens, &pos);
            continue;
        }
        pos += 1;

        var expr: std.ArrayList(Token) = .empty;
        var depth: u32 = 0;
        var ternary: u32 = 0;
        while (pos < tokens.len and tokens[pos].tag != .eof) {
            const tag = tokens[pos].tag;
            if (tag == .newline and depth == 0 and ternary == 0) {
                var peek = pos + 1;
                while (peek < tokens.len and tokens[peek].tag == .newline) peek += 1;
                const next: lexer.Tag = if (peek < tokens.len) tokens[peek].tag else .eof;
                if (next == .question or (next == .colon and ternary > 0)) {
                    pos += 1;
                    continue;
                }
                break;
            }
            if (tag == .newline) {
                pos += 1;
                continue;
            }
            switch (tag) {
                .l_paren, .l_brack, .l_brace => depth += 1,
                .r_paren, .r_brack, .r_brace => depth -|= 1,
                .question => if (depth == 0) {
                    ternary += 1;
                },
                .colon => if (depth == 0 and ternary > 0) {
                    ternary -= 1;
                },
                else => {},
            }
            try expr.append(arena, tokens[pos]);
            pos += 1;
        }
        if (expr.items.len > 0) {
            try stmts.append(arena, .{
                .id = name.text,
                .id_tag = name.tag,
                .tokens = expr.items,
                .start = name.start,
                .end = if (pos < tokens.len) tokens[pos].start else name.start,
            });
        }
    }
    return stmts.items;
}

pub const Closed = struct {
    text: []const u8,
    /// The input ended inside an unclosed string or bracket.
    incomplete: bool,
};

/// Closes an unterminated string (adding a `\` first if the text ends mid-escape), then
/// unclosed brackets in reverse order. A closing bracket that does not match is skipped.
pub fn autoClose(arena: Allocator, input: []const u8) Allocator.Error!Closed {
    var stack: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var escaped = false;
    for (input) |c| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (quote != 0) {
            if (c == '\\') escaped = true else if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '(', '[', '{' => try stack.append(arena, c),
            ')', ']', '}' => {
                const open: u8 = switch (c) {
                    ')' => '(',
                    ']' => '[',
                    else => '{',
                };
                if (stack.items.len > 0 and stack.items[stack.items.len - 1] == open) _ = stack.pop();
            },
            else => {},
        }
    }
    if (quote == 0 and stack.items.len == 0) return .{ .text = input, .incomplete = false };

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len + stack.items.len + 2);
    out.appendSliceAssumeCapacity(input);
    if (quote != 0) {
        if (escaped) out.appendAssumeCapacity('\\');
        out.appendAssumeCapacity(quote);
    }
    var j = stack.items.len;
    while (j > 0) {
        j -= 1;
        out.appendAssumeCapacity(switch (stack.items[j]) {
            '(' => ')',
            '[' => ']',
            else => '}',
        });
    }
    return .{ .text = out.items, .incomplete = true };
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "autoClose closes strings, escapes, and brackets in reverse order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Stack([open])", (try autoClose(a, "Stack([open")).text);
    try testing.expectEqualStrings("Text(\"a\\\\\")", (try autoClose(a, "Text(\"a\\")).text);
    try testing.expectEqualStrings("A(]", (try autoClose(a, "A(]")).text[0..3]);
    const done = try autoClose(a, "A(\"(\")");
    try testing.expect(!done.incomplete);
}

test "split honors brackets and multi-line ternaries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "$dark = false\nroot = $dark\n  ? darkPage\n  : lightPage\nnot a statement\nx = A([\n1,\n2])";
    const stmts = try split(a, try lexer.tokenize(a, src));
    try testing.expectEqual(@as(usize, 3), stmts.len);
    try testing.expectEqualStrings("$dark", stmts[0].id);
    try testing.expectEqual(lexer.Tag.state_var, stmts[0].id_tag);
    try testing.expectEqualStrings("root", stmts[1].id);
    try testing.expectEqual(@as(usize, 5), stmts[1].tokens.len);
    try testing.expectEqualStrings("root = $dark\n  ? darkPage\n  : lightPage", src[stmts[1].start..stmts[1].end]);
    try testing.expectEqualStrings("x", stmts[2].id);
}
