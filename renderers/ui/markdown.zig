//! Inline Markdown for `Text` (`spans`): **bold**, *italic*, `code`, ~~strike~~, and
//! [links](url). Block Markdown (`Markdown(text)`) splits into lines first and uses
//! `blocks` for headings, lists, quotes, and fences.
//!
//! The parser is forgiving, as streamed text demands: an unclosed `**` (the closing one
//! has not arrived yet) styles the rest of the text, the way it will look once it does.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,
    strike: bool = false,
    link: bool = false,
};

pub const Span = struct {
    text: []const u8,
    style: Style = .{},
    /// The target of a link span.
    url: ?[]const u8 = null,
};

/// Splits `text` into styled spans. Spans point into `text`.
pub fn spans(a: Allocator, text: []const u8) Allocator.Error![]const Span {
    var out: std.ArrayList(Span) = .empty;
    var style: Style = .{};
    var start: usize = 0;
    var i: usize = 0;
    const flush = struct {
        fn f(list: *std.ArrayList(Span), al: Allocator, s: []const u8, st: Style) Allocator.Error!void {
            if (s.len > 0) try list.append(al, .{ .text = s, .style = st });
        }
    }.f;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len and std.mem.indexOfScalar(u8, "*_`[]~\\", text[i + 1]) != null) {
            try flush(&out, a, text[start..i], style);
            try out.append(a, .{ .text = text[i + 1 .. i + 2], .style = style });
            i += 2;
            start = i;
            continue;
        }
        if (c == '`') {
            try flush(&out, a, text[start..i], style);
            const close = std.mem.indexOfScalarPos(u8, text, i + 1, '`') orelse text.len;
            var code_style = style;
            code_style.code = true;
            try flush(&out, a, text[i + 1 .. close], code_style);
            i = @min(close + 1, text.len);
            start = i;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], "**") or std.mem.startsWith(u8, text[i..], "__")) {
            try flush(&out, a, text[start..i], style);
            style.bold = !style.bold;
            i += 2;
            start = i;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], "~~")) {
            try flush(&out, a, text[start..i], style);
            style.strike = !style.strike;
            i += 2;
            start = i;
            continue;
        }
        if ((c == '*' or c == '_') and isEmphasis(text, i)) {
            try flush(&out, a, text[start..i], style);
            style.italic = !style.italic;
            i += 1;
            start = i;
            continue;
        }
        if (c == '[') {
            if (link(text, i)) |l| {
                try flush(&out, a, text[start..i], style);
                var link_style = style;
                link_style.link = true;
                try out.append(a, .{ .text = l.label, .style = link_style, .url = l.url });
                i = l.end;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    try flush(&out, a, text[start..], style);
    return out.items;
}

/// A `*` or `_` opens or closes emphasis unless it sits between word characters
/// (`snake_case`, `2*3`).
fn isEmphasis(text: []const u8, i: usize) bool {
    const before = if (i > 0) text[i - 1] else ' ';
    const after = if (i + 1 < text.len) text[i + 1] else ' ';
    const word = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c);
        }
    }.f;
    if (word(before) and word(after)) return false;
    return !(std.ascii.isWhitespace(before) and std.ascii.isWhitespace(after));
}

const Link = struct { label: []const u8, url: []const u8, end: usize };

fn link(text: []const u8, i: usize) ?Link {
    const close = std.mem.indexOfScalarPos(u8, text, i + 1, ']') orelse return null;
    if (close + 1 >= text.len or text[close + 1] != '(') return null;
    const end = std.mem.indexOfScalarPos(u8, text, close + 2, ')') orelse return null;
    return .{ .label = text[i + 1 .. close], .url = text[close + 2 .. end], .end = end + 1 };
}

pub const BlockKind = enum { paragraph, heading, bullet, number, quote, code, rule };

pub const Block = struct {
    kind: BlockKind,
    /// Heading level (1 to 6) or list nesting depth.
    level: u8 = 0,
    text: []const u8,
};

/// Splits Markdown into blocks, one per line (fenced code keeps its lines together).
pub fn blocks(a: Allocator, text: []const u8) Allocator.Error![]const Block {
    var out: std.ArrayList(Block) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var fence_start: ?usize = null;
    var offset: usize = 0;
    while (lines.next()) |line| {
        const line_start = offset;
        offset += line.len + 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (fence_start) |fs| {
                try out.append(a, .{ .kind = .code, .text = std.mem.trimEnd(u8, text[fs..line_start], "\n") });
                fence_start = null;
            } else fence_start = @min(offset, text.len);
            continue;
        }
        if (fence_start != null) continue;
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') {
            var level: u8 = 0;
            while (level < trimmed.len and trimmed[level] == '#' and level < 6) level += 1;
            try out.append(a, .{ .kind = .heading, .level = level, .text = std.mem.trimStart(u8, trimmed[level..], " ") });
        } else if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "***")) {
            try out.append(a, .{ .kind = .rule, .text = "" });
        } else if (trimmed.len > 1 and (trimmed[0] == '-' or trimmed[0] == '*' or trimmed[0] == '+') and trimmed[1] == ' ') {
            const indent = line.len - std.mem.trimStart(u8, line, " ").len;
            try out.append(a, .{ .kind = .bullet, .level = @intCast(@min(indent / 2, 6)), .text = trimmed[2..] });
        } else if (trimmed[0] == '>') {
            try out.append(a, .{ .kind = .quote, .text = std.mem.trimStart(u8, trimmed[1..], " ") });
        } else if (numbered(trimmed)) |rest| {
            try out.append(a, .{ .kind = .number, .text = rest });
        } else {
            try out.append(a, .{ .kind = .paragraph, .text = trimmed });
        }
    }
    // An unterminated fence (still streaming) shows what has arrived.
    if (fence_start) |fs| if (fs < text.len) try out.append(a, .{ .kind = .code, .text = text[fs..] });
    return out.items;
}

/// `1. text` → `text`.
fn numbered(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0 or i + 1 >= s.len or s[i] != '.' or s[i + 1] != ' ') return null;
    return s[i + 2 ..];
}

test "inline spans" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try @This().spans(arena.allocator(), "Hi **bold** and *it* `x_y` [docs](https://openui.com) snake_case");
    try std.testing.expectEqualStrings("bold", out[1].text);
    try std.testing.expect(out[1].style.bold);
    try std.testing.expect(out[3].style.italic);
    try std.testing.expect(out[5].style.code);
    try std.testing.expectEqualStrings("https://openui.com", out[7].url.?);
    try std.testing.expectEqualStrings(" snake_case", out[8].text);
}

test "an unclosed marker styles the rest, as it will look once it closes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const out = try @This().spans(arena.allocator(), "Total: **42");
    try std.testing.expect(out[1].style.bold);
}

test "blocks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const b = try blocks(arena.allocator(), "# Title\n\nText\n- one\n  - two\n1. first\n> quote\n```\ncode\n```\n---");
    try std.testing.expectEqual(BlockKind.heading, b[0].kind);
    try std.testing.expectEqual(@as(u8, 1), b[3].level);
    try std.testing.expectEqual(BlockKind.number, b[4].kind);
    try std.testing.expectEqualStrings("code", b[6].text);
    try std.testing.expectEqual(BlockKind.rule, b[7].kind);
}
