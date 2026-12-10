//! Source preparation (language.md, section 1.2): fence extraction, comment stripping,
//! and trimming, in that order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecma = @import("ecma.zig");

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Skips JavaScript `\s` (whitespace and line terminators) from `i`.
fn skipSpace(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        const d = ecma.decodeAt(s, i);
        if (!ecma.isJsWhitespace(d.cp)) break;
        i += d.len;
    }
    return i;
}

/// `/^\s*\$?[A-Za-z_]\w*\s*=(?!=)/`: text that starts a statement (`name =`).
pub fn startsStatement(s: []const u8) bool {
    var i = skipSpace(s, 0);
    if (i < s.len and s[i] == '$') i += 1;
    if (i >= s.len or !(std.ascii.isAlphabetic(s[i]) or s[i] == '_')) return false;
    while (i < s.len and isWordChar(s[i])) i += 1;
    i = skipSpace(s, i);
    return i < s.len and s[i] == '=' and !(i + 1 < s.len and s[i + 1] == '=');
}

const FenceLine = struct { tag: []const u8, rest: []const u8 };

/// `/^[ \t]*```[ \t]*([\w.+-]*)[ \t]*(.*?)[ \t]*\r?$/`: a fence line, its tag, and the text
/// after the tag.
fn fenceLine(line: []const u8) ?FenceLine {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (!std.mem.startsWith(u8, line[i..], "```")) return null;
    i += 3;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    const tag_start = i;
    while (i < line.len and (isWordChar(line[i]) or line[i] == '.' or line[i] == '+' or line[i] == '-')) i += 1;
    const tag = line[tag_start..i];
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    var end = line.len;
    if (end > i and line[end - 1] == '\r') end -= 1;
    while (end > i and (line[end - 1] == ' ' or line[end - 1] == '\t')) end -= 1;
    return .{ .tag = tag, .rest = line[i..end] };
}

/// Tracks double-quoted strings and bracket depth across code lines, so a fence line
/// inside a string does not count and a statement's continuation lines are scanned.
const CodeScan = struct {
    open: bool = false,
    depth: u32 = 0,

    fn feed(scan: *CodeScan, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (scan.open) {
                if (c == '\\') i += 1 else if (c == '"') scan.open = false;
            } else switch (c) {
                '"' => scan.open = true,
                '(', '[', '{' => scan.depth += 1,
                ')', ']', '}' => scan.depth -|= 1,
                else => {},
            }
        }
    }
};

/// Whether a block's first code line, after blank and comment lines, starts a statement.
fn startsProgram(block: []const u8) bool {
    var rest = block;
    while (true) {
        const at = skipSpace(rest, 0);
        const after = rest[at..];
        if (!(std.mem.startsWith(u8, after, "//") or std.mem.startsWith(u8, after, "#"))) break;
        const nl = std.mem.indexOfScalar(u8, after, '\n') orelse break;
        rest = after[nl + 1 ..];
    }
    return startsStatement(rest);
}

/// Takes the program out of markdown code fences, or returns the input when no fence
/// holds one. The result may point into `input`.
pub fn stripFences(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, input, "```") == null) return input;

    var blocks: std.ArrayList([]const u8) = .empty;
    var outside: std.ArrayList(u8) = .empty;
    var outside_has_statement = false;
    var outside_lines: usize = 0;
    var body: ?std.ArrayList(u8) = null;
    var body_lines: usize = 0;
    var script = false;
    var scan: CodeScan = .{};

    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const fence = if (scan.open) null else fenceLine(line);
        if (fence == null) {
            if (script) continue;
            if (body) |*b| {
                if (body_lines > 0) try b.append(arena, '\n');
                try b.appendSlice(arena, line);
                body_lines += 1;
            } else {
                if (outside_lines > 0) try outside.append(arena, '\n');
                try outside.appendSlice(arena, line);
                outside_lines += 1;
                if (startsStatement(line)) outside_has_statement = true;
            }
            // Every line inside a fence is code. Outside one, only a statement and its
            // continuation lines are, so a quote in prose (`5"`) is harmless.
            if (scan.open or scan.depth > 0 or body != null or startsStatement(line)) scan.feed(line);
            continue;
        }
        scan.depth = 0; // a fence line ends any statement
        const f = fence.?;
        if (body) |b| {
            // Any fence line closes an open block; the rest of that line is ignored.
            if (!script) try blocks.append(arena, b.items);
            body = null;
            script = false;
            continue;
        }
        if (std.mem.indexOf(u8, f.rest, "```") != null) continue; // inline code in prose
        script = std.ascii.eqlIgnoreCase(f.tag, "openui-js");
        body = .empty;
        body_lines = 0;
        // Code may follow the tag on the opening line: ```openui root = Stack([
        if (startsStatement(f.rest)) {
            try body.?.appendSlice(arena, f.rest);
            body_lines = 1;
        } else if (f.tag.len > 0 and f.rest.len > 0 and f.rest[0] == '=' and !(f.rest.len > 1 and f.rest[1] == '=')) {
            try body.?.appendSlice(arena, f.tag);
            try body.?.append(arena, ' ');
            try body.?.appendSlice(arena, f.rest);
            body_lines = 1;
        }
    }
    if (body) |b| if (!script) try blocks.append(arena, b.items); // unterminated (streaming)

    const joined = try std.mem.join(arena, "\n", blocks.items);
    for (blocks.items) |b| if (startsProgram(b)) return joined;
    // No fence starts a program: use an unfenced program (a stray closing fence, or
    // fenced helpers after the program).
    var all_blank = true;
    for (blocks.items) |b| {
        if (ecma.trim(b).len != 0) all_blank = false;
    }
    return if (outside_has_statement or all_blank) outside.items else joined;
}

/// Removes `//` and `#` comments outside strings. Strings may span lines.
pub fn stripComments(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, input, "/#") == null) return input;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, input.len);
    var quote: u8 = 0;
    var lines = std.mem.splitScalar(u8, input, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.appendAssumeCapacity('\n');
        first = false;
        var keep = line;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (quote != 0) {
                if (c == '\\' and i + 1 < line.len) {
                    i += 1;
                } else if (c == quote) quote = 0;
                continue;
            }
            if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '#' or (c == '/' and i + 1 < line.len and line[i + 1] == '/')) {
                keep = ecma.trimEnd(line[0..i]);
                break;
            }
        }
        out.appendSliceAssumeCapacity(keep);
    }
    return out.items;
}

/// Prepares raw model output for the parser: fences, comments, whitespace.
pub fn preprocess(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const fenced = try stripFences(arena, ecma.trim(input));
    return ecma.trim(try stripComments(arena, fenced));
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

fn expectPrepared(expected: []const u8, input: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try preprocess(arena.allocator(), input));
}

test "statement starts" {
    try testing.expect(startsStatement("root = Stack([])"));
    try testing.expect(startsStatement("  $x=1"));
    try testing.expect(!startsStatement("a == b"));
    try testing.expect(!startsStatement("Here you go:"));
    try testing.expect(!startsStatement("1a = 2"));
}

test "fences: multiple blocks join, an unterminated one runs to the end" {
    try expectPrepared(
        "root = Stack([a, b])\na = Text(\"use ``` here\")\nb = Text(\"B\")",
        "First part:\n```openui\nroot = Stack([a, b])\na = Text(\"use ``` here\")\n```\nAnd the rest:\n```openui\nb = Text(\"B\")\n",
    );
}

test "fences: code on the opening line, inline code, script blocks" {
    try expectPrepared("root = Stack([])", "```openui root = Stack([])\n```");
    try expectPrepared("root = Stack([])", "```root = Stack([])\n```");
    try expectPrepared("root = A()", "Use ```x``` inline.\n```openui\nroot = A()\n```\n```openui-js\nx = 1\n```");
}

test "fences: an unfenced program wins over fenced helpers" {
    try expectPrepared("root = A()", "root = A()\n```js\nconsole.log(1)\n```");
    try expectPrepared("Just prose.", "Just prose.\n```\n```");
}

test "comments are stripped outside strings, across multi-line strings" {
    try expectPrepared(
        "root = Stack([t])\n\nt = Text(\"a // not\")\nv = Text(\"one\n// still\")",
        "root = Stack([t]) // the page\n# note\nt = Text(\"a // not\")\nv = Text(\"one\n// still\")",
    );
    try expectPrepared("u = Text('b # kept')", "u = Text('b # kept')");
}
