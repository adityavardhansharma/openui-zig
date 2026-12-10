//! The OpenUI Lang lexer (language.md, section 1.3).
//!
//! Lexing never fails: a character that matches no rule is skipped, an unterminated
//! string ends at the end of the input, and a malformed escape falls back to the raw
//! text. Newlines are tokens because they end statements at bracket depth zero.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Tag = enum(u8) {
    newline,
    l_paren,
    r_paren,
    l_brack,
    r_brack,
    l_brace,
    r_brace,
    comma,
    colon,
    equals,
    kw_true,
    kw_false,
    kw_null,
    eof,
    /// A string literal; `text` holds the unescaped value.
    str,
    /// A number literal; `num` holds the value.
    num,
    /// A name starting with a lowercase letter or `_`; becomes a reference.
    ident,
    /// A name starting with an uppercase letter; a component name before `(`.
    type_name,
    /// `$name`; `text` includes the `$`.
    state_var,
    dot,
    plus,
    minus,
    star,
    slash,
    percent,
    eq_eq,
    not_eq,
    greater,
    less,
    greater_eq,
    less_eq,
    @"and",
    @"or",
    not,
    question,
    /// `@Name`; `text` is the name without the `@`.
    builtin_call,
};

pub const Token = struct {
    tag: Tag,
    /// Identifier or state name, the unescaped string, or the builtin name.
    text: []const u8 = "",
    num: f64 = 0,
    /// Source offset of identifiers, state names, newlines and EOF (statement boundaries).
    start: u32 = 0,

    /// True for tokens after which `-` is subtraction rather than a negative literal.
    fn isValue(t: Token) bool {
        return switch (t.tag) {
            .num, .str, .ident, .type_name, .r_paren, .r_brack, .kw_true, .kw_false, .kw_null, .state_var, .builtin_call => true,
            else => false,
        };
    }
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Tokenizes `src`. Token text either points into `src` or is allocated in `arena`.
pub fn tokenize(arena: Allocator, src: []const u8) Allocator.Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    try tokens.ensureTotalCapacity(arena, src.len / 3 + 4);
    const n = src.len;
    var i: usize = 0;

    while (i < n) {
        while (i < n and (src[i] == ' ' or src[i] == '\t' or src[i] == '\r')) i += 1;
        if (i >= n) break;
        const c = src[i];

        const single: ?Tag = switch (c) {
            '\n' => .newline,
            '(' => .l_paren,
            ')' => .r_paren,
            '[' => .l_brack,
            ']' => .r_brack,
            '{' => .l_brace,
            '}' => .r_brace,
            ',' => .comma,
            ':' => .colon,
            '.' => .dot,
            '?' => .question,
            '+' => .plus,
            '*' => .star,
            '%' => .percent,
            else => null,
        };
        if (single) |tag| {
            try tokens.append(arena, .{ .tag = tag, .start = @intCast(i) });
            i += 1;
            continue;
        }

        const next: u8 = if (i + 1 < n) src[i + 1] else 0;
        switch (c) {
            '=', '!', '>', '<' => {
                const doubled = next == '=';
                const tag: Tag = switch (c) {
                    '=' => if (doubled) .eq_eq else .equals,
                    '!' => if (doubled) .not_eq else .not,
                    '>' => if (doubled) .greater_eq else .greater,
                    else => if (doubled) .less_eq else .less,
                };
                try tokens.append(arena, .{ .tag = tag });
                i += if (doubled) 2 else 1;
                continue;
            },
            // A single `&` or `|` means `&&` or `||`.
            '&', '|' => {
                try tokens.append(arena, .{ .tag = if (c == '&') .@"and" else .@"or" });
                i += if (next == c) 2 else 1;
                continue;
            },
            '#' => {
                while (i < n and src[i] != '\n') i += 1;
                continue;
            },
            '/' => {
                if (next == '/') {
                    while (i < n and src[i] != '\n') i += 1;
                } else {
                    try tokens.append(arena, .{ .tag = .slash });
                    i += 1;
                }
                continue;
            },
            '"' => {
                const start = i;
                i += 1;
                var closed = false;
                while (i < n) {
                    if (src[i] == '\\') {
                        i += 2;
                    } else if (src[i] == '"') {
                        i += 1;
                        closed = true;
                        break;
                    } else i += 1;
                }
                i = @min(i, n);
                const body = src[start + 1 .. if (closed) i - 1 else i];
                const value = (try unescapeJson(arena, body)) orelse stripQuotes(src[start..i]);
                try tokens.append(arena, .{ .tag = .str, .text = value });
                continue;
            },
            '\'' => {
                i += 1;
                var out: std.ArrayList(u8) = .empty;
                while (i < n) {
                    if (src[i] == '\\') {
                        i += 1;
                        if (i < n) {
                            try out.append(arena, switch (src[i]) {
                                'n' => '\n',
                                't' => '\t',
                                else => |e| e, // `\'`, `\\`, and any other character as is
                            });
                            i += 1;
                        }
                    } else if (src[i] == '\'') {
                        i += 1;
                        break;
                    } else {
                        try out.append(arena, src[i]);
                        i += 1;
                    }
                }
                try tokens.append(arena, .{ .tag = .str, .text = out.items });
                continue;
            },
            '$' => if (isIdentStart(next)) {
                const start = i;
                i += 1;
                while (i < n and isIdentChar(src[i])) i += 1;
                try tokens.append(arena, .{ .tag = .state_var, .text = src[start..i], .start = @intCast(start) });
                continue;
            },
            '@' => if (isIdentStart(next)) {
                i += 1;
                const start = i;
                while (i < n and isIdentChar(src[i])) i += 1;
                try tokens.append(arena, .{ .tag = .builtin_call, .text = src[start..i], .start = @intCast(start - 1) });
                continue;
            },
            else => {},
        }

        // `-` starts a number only when a digit follows and the previous token is not a value.
        if (c == '-') {
            const after_value = tokens.items.len > 0 and tokens.items[tokens.items.len - 1].isValue();
            if (after_value or !isDigit(next)) {
                try tokens.append(arena, .{ .tag = .minus });
                i += 1;
                continue;
            }
        }

        if (isDigit(c) or c == '-') {
            const start = i;
            if (src[i] == '-') i += 1;
            while (i < n and isDigit(src[i])) i += 1;
            if (i + 1 < n and src[i] == '.' and isDigit(src[i + 1])) {
                i += 1;
                while (i < n and isDigit(src[i])) i += 1;
            }
            if (i < n and (src[i] == 'e' or src[i] == 'E')) {
                i += 1;
                if (i < n and (src[i] == '+' or src[i] == '-')) i += 1;
                while (i < n and isDigit(src[i])) i += 1;
            }
            // A dangling exponent (`1e`) is not a usable number: it reads as NaN.
            const value = std.fmt.parseFloat(f64, src[start..i]) catch std.math.nan(f64);
            try tokens.append(arena, .{ .tag = .num, .num = value });
            continue;
        }

        if (isIdentStart(c)) {
            const start = i;
            while (i < n and isIdentChar(src[i])) i += 1;
            const word = src[start..i];
            const tag: Tag = if (std.mem.eql(u8, word, "true"))
                .kw_true
            else if (std.mem.eql(u8, word, "false"))
                .kw_false
            else if (std.mem.eql(u8, word, "null"))
                .kw_null
            else if (std.ascii.isUpper(c))
                .type_name
            else
                .ident;
            try tokens.append(arena, .{ .tag = tag, .text = word, .start = @intCast(start) });
            continue;
        }

        i += 1; // any other character (`;`, emoji bytes, ...) is skipped
    }

    try tokens.append(arena, .{ .tag = .eof, .start = @intCast(n) });
    return tokens.items;
}

/// `"abc` or `"abc"` without its quotes: the reference client's fallback for a string
/// JSON cannot parse.
fn stripQuotes(raw: []const u8) []const u8 {
    var s = raw;
    if (s.len > 0 and s[0] == '"') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '"') s = s[0 .. s.len - 1];
    return s;
}

fn hex4(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    return std.fmt.parseInt(u16, s[0..4], 16) catch null;
}

/// Unescapes the body of a double-quoted string as JSON does. Returns null when JSON
/// would reject it (an unknown escape, a short `\u`, or a raw control character).
fn unescapeJson(arena: Allocator, body: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, body, '\\') == null) {
        for (body) |b| if (b < 0x20) return null;
        return body;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, body.len);
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c < 0x20) return null;
        if (c != '\\') {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        if (i + 1 >= body.len) return null;
        const e = body[i + 1];
        i += 2;
        switch (e) {
            '"', '\\', '/' => out.appendAssumeCapacity(e),
            'b' => out.appendAssumeCapacity(0x08),
            'f' => out.appendAssumeCapacity(0x0C),
            'n' => out.appendAssumeCapacity('\n'),
            'r' => out.appendAssumeCapacity('\r'),
            't' => out.appendAssumeCapacity('\t'),
            'u' => {
                const hi = hex4(body[i..]) orelse return null;
                i += 4;
                var cp: u21 = hi;
                if (hi >= 0xD800 and hi <= 0xDBFF and i + 6 <= body.len and body[i] == '\\' and body[i + 1] == 'u') {
                    if (hex4(body[i + 2 ..])) |lo| if (lo >= 0xDC00 and lo <= 0xDFFF) {
                        cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (lo - 0xDC00);
                        i += 6;
                    };
                }
                // A lone surrogate has no UTF-8 form: it becomes U+FFFD.
                if (cp >= 0xD800 and cp <= 0xDFFF) cp = 0xFFFD;
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                try out.appendSlice(arena, buf[0..len]);
            },
            else => return null,
        }
    }
    return out.items;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

fn tagsOf(src: []const u8) ![]Tag {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const tokens = try tokenize(arena.allocator(), src);
    const tags = try std.testing.allocator.alloc(Tag, tokens.len);
    for (tokens, tags) |t, *tag| tag.* = t.tag;
    return tags;
}

test "minus after a value is subtraction, elsewhere a negative literal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const toks = try tokenize(arena.allocator(), "[1 -2, -5] }-3");
    const expected = [_]Tag{ .l_brack, .num, .minus, .num, .comma, .num, .r_brack, .r_brace, .num, .eof };
    try std.testing.expectEqual(expected.len, toks.len);
    for (expected, toks) |e, t| try std.testing.expectEqual(e, t.tag);
    try std.testing.expectEqual(@as(f64, -5), toks[5].num);
    try std.testing.expectEqual(@as(f64, -3), toks[8].num);
}

test "string escapes follow JSON for double quotes and a small set for single quotes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tokenize(a, "\"q\\\"d\\\\b\\tt\\u0041\" 'it\\'s' 'x\\ny' \"\\uD83D\\uDE00\" \"bad\\x\"");
    try std.testing.expectEqualStrings("q\"d\\b\ttA", t[0].text);
    try std.testing.expectEqualStrings("it's", t[1].text);
    try std.testing.expectEqualStrings("x\ny", t[2].text);
    try std.testing.expectEqualStrings("😀", t[3].text);
    try std.testing.expectEqualStrings("bad\\x", t[4].text);
}

test "comments, unknown characters, and names" {
    const tags = try tagsOf("a = $b; # note\n@Count(X) // c");
    defer std.testing.allocator.free(tags);
    const expected = [_]Tag{ .ident, .equals, .state_var, .newline, .builtin_call, .l_paren, .type_name, .r_paren, .eof };
    try std.testing.expectEqualSlices(Tag, &expected, tags);
}

test "operators, including single & and |" {
    const tags = try tagsOf("a == b != c >= d <= e && f || g & h | i !j");
    defer std.testing.allocator.free(tags);
    const expected = [_]Tag{ .ident, .eq_eq, .ident, .not_eq, .ident, .greater_eq, .ident, .less_eq, .ident, .@"and", .ident, .@"or", .ident, .@"and", .ident, .@"or", .ident, .not, .ident, .eof };
    try std.testing.expectEqualSlices(Tag, &expected, tags);
}

test "a dot is part of a number only when a digit follows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = try tokenize(arena.allocator(), "1. 2.5 m.0.1 1e3");
    try std.testing.expectEqual(Tag.num, t[0].tag);
    try std.testing.expectEqual(Tag.dot, t[1].tag);
    try std.testing.expectEqual(@as(f64, 2.5), t[2].num);
    try std.testing.expectEqual(Tag.dot, t[4].tag);
    try std.testing.expectEqual(@as(f64, 0.1), t[5].num);
    try std.testing.expectEqual(@as(f64, 1000), t[6].num);
}
