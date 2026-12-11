//! A small, language-agnostic highlighter for `Code` blocks and OpenUI Lang source:
//! strings, numbers, comments, keywords, type names, and calls. It never fails: any
//! byte it does not recognize is plain text, so half-streamed code highlights fine.

const std = @import("std");

pub const Kind = enum { plain, keyword, string, number, comment, type_name, call, punct };

pub const Token = struct { kind: Kind, text: []const u8 };

const keywords = [_][]const u8{
    "fn",     "const",    "var",      "pub",   "return",    "if",        "else", "while",  "for",    "in",
    "struct", "enum",     "union",    "try",   "catch",     "defer",     "null", "true",   "false",  "and",
    "or",     "let",      "function", "def",   "class",     "import",    "from", "export", "async",  "await",
    "break",  "continue", "switch",   "match", "type",      "interface", "impl", "self",   "orelse", "comptime",
    "usize",  "isize",    "u8",       "u16",   "u32",       "u64",       "i8",   "i16",    "i32",    "i64",
    "f32",    "f64",      "bool",     "void",  "undefined", "new",       "this", "None",   "True",   "False",
};

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub const Tokens = struct {
    src: []const u8,
    i: usize = 0,

    pub fn next(t: *Tokens) ?Token {
        const s = t.src;
        if (t.i >= s.len) return null;
        const start = t.i;
        const c = s[t.i];
        const kind: Kind = blk: {
            if (c == '/' and t.i + 1 < s.len and s[t.i + 1] == '/') {
                while (t.i < s.len and s[t.i] != '\n') t.i += 1;
                break :blk .comment;
            }
            if (c == '"' or c == '\'' or c == '`') {
                t.i += 1;
                while (t.i < s.len and s[t.i] != c and s[t.i] != '\n') : (t.i += 1) {
                    if (s[t.i] == '\\' and t.i + 1 < s.len) t.i += 1;
                }
                if (t.i < s.len and s[t.i] == c) t.i += 1;
                break :blk .string;
            }
            if (std.ascii.isDigit(c)) {
                while (t.i < s.len and (isIdent(s[t.i]) or s[t.i] == '.')) t.i += 1;
                break :blk .number;
            }
            if (isIdent(c) or c == '@' or c == '$') {
                t.i += 1;
                while (t.i < s.len and isIdent(s[t.i])) t.i += 1;
                const word = s[start..t.i];
                if (c == '$') break :blk .keyword;
                if (c == '@') break :blk .call;
                for (keywords) |k| if (std.mem.eql(u8, k, word)) break :blk .keyword;
                if (std.ascii.isUpper(c)) break :blk .type_name;
                if (t.i < s.len and s[t.i] == '(') break :blk .call;
                break :blk .plain;
            }
            if (std.ascii.isWhitespace(c)) {
                while (t.i < s.len and std.ascii.isWhitespace(s[t.i])) t.i += 1;
                break :blk .plain;
            }
            // One UTF-8 sequence or one punctuation byte.
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            t.i = @min(s.len, t.i + len);
            break :blk if (len == 1 and std.ascii.isPrint(c)) .punct else .plain;
        };
        return .{ .kind = kind, .text = s[start..t.i] };
    }
};

test "tokens cover the source and classify common shapes" {
    const src = "const x = Card(\"hi\", 42) // done\n@Run($count)";
    var it: Tokens = .{ .src = src };
    var total: usize = 0;
    var kinds: std.ArrayList(Kind) = .empty;
    defer kinds.deinit(std.testing.allocator);
    while (it.next()) |tok| {
        total += tok.text.len;
        if (tok.kind != .plain and tok.kind != .punct) try kinds.append(std.testing.allocator, tok.kind);
    }
    try std.testing.expectEqual(src.len, total);
    try std.testing.expectEqualSlices(Kind, &.{ .keyword, .type_name, .string, .number, .comment, .call, .keyword }, kinds.items);
}
