//! A small ECMAScript regular expression engine for the `pattern` validation rule
//! (language.md, section 5.4).
//!
//! The spec requires the features common to ECMAScript and ICU: character classes,
//! quantifiers (greedy and lazy), anchors, groups, alternation, and lookahead. It works on
//! Unicode code points with no flags. Matching backtracks with a step budget, so a
//! pathological pattern gives up (and the rule passes) instead of hanging the UI.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecma = @import("ecma.zig");

const Range = struct { lo: u21, hi: u21 };

const Class = struct {
    ranges: []const Range,
    negated: bool,

    fn matches(c: Class, cp: u21) bool {
        var hit = false;
        for (c.ranges) |r| {
            if (cp >= r.lo and cp <= r.hi) {
                hit = true;
                break;
            }
        }
        return hit != c.negated;
    }
};

const Node = union(enum) {
    char: u21,
    class: Class,
    any,
    start,
    end,
    word_boundary: bool, // true for \B
    group: []const []const Node,
    look: struct { alts: []const []const Node, negate: bool },
    repeat: struct { node: *const Node, min: u32, max: ?u32, greedy: bool },
};

pub const Regex = struct {
    alts: []const []const Node,

    /// Compiles `pattern`. Allocations live in `arena`.
    pub fn compile(arena: Allocator, pattern: []const u8) error{ OutOfMemory, InvalidPattern }!Regex {
        var p: Parser = .{ .a = arena, .src = pattern };
        const alts = try p.alternation();
        if (p.i != p.src.len) return error.InvalidPattern;
        return .{ .alts = alts };
    }

    /// `RegExp.prototype.test`: whether the pattern matches anywhere in `input`.
    pub fn test_(re: Regex, input: []const u8) bool {
        var m: Matcher = .{ .input = input };
        var start: usize = 0;
        while (true) {
            for (re.alts) |alt| {
                if (m.run(alt, start, null)) return true;
                if (m.exhausted) return false;
            }
            if (start >= input.len) return false;
            start += ecma.decodeAt(input, start).len;
        }
    }
};

/// Compiles and tests in one call. An invalid pattern returns null.
pub fn matches(arena: Allocator, pattern: []const u8, input: []const u8) error{OutOfMemory}!?bool {
    const re = Regex.compile(arena, pattern) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => return null,
    };
    return re.test_(input);
}

// ─── Parsing ────────────────────────────────────────────────────────────────

const digit: []const Range = &.{.{ .lo = '0', .hi = '9' }};
const word: []const Range = &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } };
const space: []const Range = &.{
    .{ .lo = 0x09, .hi = 0x0D },     .{ .lo = 0x20, .hi = 0x20 },     .{ .lo = 0xA0, .hi = 0xA0 },
    .{ .lo = 0x1680, .hi = 0x1680 }, .{ .lo = 0x2000, .hi = 0x200A }, .{ .lo = 0x2028, .hi = 0x2029 },
    .{ .lo = 0x202F, .hi = 0x202F }, .{ .lo = 0x205F, .hi = 0x205F }, .{ .lo = 0x3000, .hi = 0x3000 },
    .{ .lo = 0xFEFF, .hi = 0xFEFF },
};

const Parser = struct {
    a: Allocator,
    src: []const u8,
    i: usize = 0,

    const Error = error{ OutOfMemory, InvalidPattern };

    fn peek(p: *const Parser) ?u8 {
        return if (p.i < p.src.len) p.src[p.i] else null;
    }

    fn nextCodePoint(p: *Parser) u21 {
        const d = ecma.decodeAt(p.src, p.i);
        p.i += d.len;
        return d.cp;
    }

    fn alternation(p: *Parser) Error![]const []const Node {
        var alts: std.ArrayList([]const Node) = .empty;
        try alts.append(p.a, try p.sequence());
        while (p.peek() == '|') {
            p.i += 1;
            try alts.append(p.a, try p.sequence());
        }
        return alts.items;
    }

    fn sequence(p: *Parser) Error![]const Node {
        var items: std.ArrayList(Node) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            const item = try p.quantified(try p.atom());
            try items.append(p.a, item);
        }
        return items.items;
    }

    fn quantified(p: *Parser, item: Node) Error!Node {
        const c = p.peek() orelse return item;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (c) {
            '*' => p.i += 1,
            '+' => {
                p.i += 1;
                min = 1;
            },
            '?' => {
                p.i += 1;
                max = 1;
            },
            '{' => {
                const save = p.i;
                p.i += 1;
                const lo = p.number() orelse {
                    p.i = save; // `{` that is not a quantifier is a literal
                    return item;
                };
                min = lo;
                max = lo;
                if (p.peek() == ',') {
                    p.i += 1;
                    max = p.number();
                }
                if (p.peek() != '}') {
                    p.i = save;
                    return item;
                }
                p.i += 1;
            },
            else => return item,
        }
        switch (item) {
            .start, .end, .word_boundary, .look => return error.InvalidPattern,
            else => {},
        }
        var greedy = true;
        if (p.peek() == '?') {
            p.i += 1;
            greedy = false;
        }
        const inner = try p.a.create(Node);
        inner.* = item;
        return .{ .repeat = .{ .node = inner, .min = min, .max = max, .greedy = greedy } };
    }

    fn number(p: *Parser) ?u32 {
        const start = p.i;
        while (p.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            p.i += 1;
        }
        if (p.i == start) return null;
        return std.fmt.parseInt(u32, p.src[start..p.i], 10) catch null;
    }

    fn atom(p: *Parser) Error!Node {
        const c = p.peek().?;
        switch (c) {
            '^' => {
                p.i += 1;
                return .start;
            },
            '$' => {
                p.i += 1;
                return .end;
            },
            '.' => {
                p.i += 1;
                return .any;
            },
            '(' => {
                p.i += 1;
                var look: ?bool = null;
                if (p.peek() == '?') {
                    p.i += 1;
                    const kind = p.peek() orelse return error.InvalidPattern;
                    p.i += 1;
                    switch (kind) {
                        ':' => {},
                        '=' => look = false,
                        '!' => look = true,
                        '<' => {
                            // A named group `(?<name>...)` matches like a plain group.
                            if (p.peek() == '=' or p.peek() == '!') return error.InvalidPattern; // lookbehind
                            while (p.peek()) |x| {
                                p.i += 1;
                                if (x == '>') break;
                            }
                        },
                        else => return error.InvalidPattern,
                    }
                }
                const alts = try p.alternation();
                if (p.peek() != ')') return error.InvalidPattern;
                p.i += 1;
                if (look) |negate| return .{ .look = .{ .alts = alts, .negate = negate } };
                return .{ .group = alts };
            },
            '[' => return p.class(),
            '\\' => {
                p.i += 1;
                return p.escape(false);
            },
            '*', '+', '?' => return error.InvalidPattern,
            else => return .{ .char = p.nextCodePoint() },
        }
    }

    /// An escape after `\`. Inside a class, `\b` is a backspace.
    fn escape(p: *Parser, in_class: bool) Error!Node {
        if (p.i >= p.src.len) return error.InvalidPattern;
        const c = p.src[p.i];
        p.i += 1;
        return switch (c) {
            'd' => .{ .class = .{ .ranges = digit, .negated = false } },
            'D' => .{ .class = .{ .ranges = digit, .negated = true } },
            'w' => .{ .class = .{ .ranges = word, .negated = false } },
            'W' => .{ .class = .{ .ranges = word, .negated = true } },
            's' => .{ .class = .{ .ranges = space, .negated = false } },
            'S' => .{ .class = .{ .ranges = space, .negated = true } },
            'b' => if (in_class) .{ .char = 0x08 } else .{ .word_boundary = false },
            'B' => .{ .word_boundary = true },
            't' => .{ .char = '\t' },
            'n' => .{ .char = '\n' },
            'r' => .{ .char = '\r' },
            'f' => .{ .char = 0x0C },
            'v' => .{ .char = 0x0B },
            '0' => .{ .char = 0 },
            'x' => .{ .char = try p.hex(2) },
            'u' => blk: {
                if (p.peek() == '{') {
                    p.i += 1;
                    const start = p.i;
                    while (p.peek()) |x| {
                        if (x == '}') break;
                        p.i += 1;
                    }
                    const cp = std.fmt.parseInt(u21, p.src[start..p.i], 16) catch return error.InvalidPattern;
                    p.i += 1;
                    break :blk .{ .char = cp };
                }
                break :blk .{ .char = try p.hex(4) };
            },
            '1'...'9' => error.InvalidPattern, // backreferences are not required
            else => blk: {
                p.i -= 1;
                break :blk .{ .char = p.nextCodePoint() };
            },
        };
    }

    fn hex(p: *Parser, n: usize) Error!u21 {
        if (p.i + n > p.src.len) return error.InvalidPattern;
        const v = std.fmt.parseInt(u21, p.src[p.i .. p.i + n], 16) catch return error.InvalidPattern;
        p.i += n;
        return v;
    }

    fn class(p: *Parser) Error!Node {
        p.i += 1; // [
        var negated = false;
        if (p.peek() == '^') {
            p.i += 1;
            negated = true;
        }
        var ranges: std.ArrayList(Range) = .empty;
        var first = true;
        while (true) {
            const c = p.peek() orelse return error.InvalidPattern;
            if (c == ']' and !first) break;
            if (c == ']' and first) break; // `[]` matches nothing, `[^]` anything
            first = false;
            const lo = try p.classAtom(&ranges);
            const lo_cp = lo orelse continue;
            if (p.peek() == '-' and p.i + 1 < p.src.len and p.src[p.i + 1] != ']') {
                p.i += 1;
                const hi = (try p.classAtom(&ranges)) orelse {
                    try ranges.append(p.a, .{ .lo = lo_cp, .hi = lo_cp });
                    try ranges.append(p.a, .{ .lo = '-', .hi = '-' });
                    continue;
                };
                if (hi < lo_cp) return error.InvalidPattern;
                try ranges.append(p.a, .{ .lo = lo_cp, .hi = hi });
            } else {
                try ranges.append(p.a, .{ .lo = lo_cp, .hi = lo_cp });
            }
        }
        p.i += 1; // ]
        return .{ .class = .{ .ranges = ranges.items, .negated = negated } };
    }

    /// One class member: a code point, or null after adding a shorthand class's ranges.
    fn classAtom(p: *Parser, ranges: *std.ArrayList(Range)) Error!?u21 {
        if (p.peek() != '\\') return p.nextCodePoint();
        p.i += 1;
        const node = try p.escape(true);
        switch (node) {
            .char => |cp| return cp,
            .class => |c| {
                if (!c.negated) {
                    try ranges.appendSlice(p.a, c.ranges);
                } else {
                    // The complement of a shorthand, as explicit ranges.
                    var lo: u21 = 0;
                    for (c.ranges) |r| {
                        if (r.lo > lo) try ranges.append(p.a, .{ .lo = lo, .hi = r.lo - 1 });
                        lo = r.hi + 1;
                    }
                    try ranges.append(p.a, .{ .lo = lo, .hi = 0x10FFFF });
                }
                return null;
            },
            else => return error.InvalidPattern,
        }
    }
};

// ─── Matching ───────────────────────────────────────────────────────────────

/// What remains to match after the current sequence: more of a sequence, or more
/// iterations of a repeat.
const Cont = struct {
    seq: []const Node = &.{},
    repeat: ?struct { node: *const Node, min: u32, max: ?u32, greedy: bool, count: u32, start: usize } = null,
    next: ?*const Cont,
};

const Matcher = struct {
    input: []const u8,
    steps: u32 = 0,
    exhausted: bool = false,

    const budget = 200_000;

    fn isWordAt(m: *const Matcher, pos: usize) bool {
        if (pos >= m.input.len) return false;
        const c = m.input[pos];
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn isWordBefore(m: *const Matcher, pos: usize) bool {
        if (pos == 0) return false;
        const c = m.input[pos - 1];
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn resume_(m: *Matcher, pos: usize, cont: ?*const Cont) bool {
        const c = cont orelse return true;
        if (c.repeat) |r| return m.repeatFrom(r.node, r.min, r.max, r.greedy, r.count, r.start, pos, c.next);
        return m.run(c.seq, pos, c.next);
    }

    fn run(m: *Matcher, seq: []const Node, pos: usize, cont: ?*const Cont) bool {
        m.steps += 1;
        if (m.steps > budget) {
            m.exhausted = true;
            return false;
        }
        if (seq.len == 0) return m.resume_(pos, cont);
        const rest = seq[1..];
        switch (seq[0]) {
            .char => |want| {
                if (pos >= m.input.len) return false;
                const d = ecma.decodeAt(m.input, pos);
                return d.cp == want and m.run(rest, pos + d.len, cont);
            },
            .class => |cls| {
                if (pos >= m.input.len) return false;
                const d = ecma.decodeAt(m.input, pos);
                return cls.matches(d.cp) and m.run(rest, pos + d.len, cont);
            },
            .any => {
                if (pos >= m.input.len) return false;
                const d = ecma.decodeAt(m.input, pos);
                if (d.cp == '\n' or d.cp == '\r' or d.cp == 0x2028 or d.cp == 0x2029) return false;
                return m.run(rest, pos + d.len, cont);
            },
            .start => return pos == 0 and m.run(rest, pos, cont),
            .end => return pos == m.input.len and m.run(rest, pos, cont),
            .word_boundary => |negated| {
                const at = m.isWordBefore(pos) != m.isWordAt(pos);
                return at != negated and m.run(rest, pos, cont);
            },
            .group => |alts| {
                const next: Cont = .{ .seq = rest, .next = cont };
                for (alts) |alt| if (m.run(alt, pos, &next)) return true;
                return false;
            },
            .look => |l| {
                var found = false;
                for (l.alts) |alt| if (m.run(alt, pos, null)) {
                    found = true;
                    break;
                };
                return found != l.negate and m.run(rest, pos, cont);
            },
            .repeat => |r| {
                const next: Cont = .{ .seq = rest, .next = cont };
                return m.repeatFrom(r.node, r.min, r.max, r.greedy, 0, pos, pos, &next);
            },
        }
    }

    /// Matches more iterations of `node` (already matched `count` times), then `cont`.
    fn repeatFrom(m: *Matcher, node: *const Node, min: u32, max: ?u32, greedy: bool, count: u32, iter_start: usize, pos: usize, cont: ?*const Cont) bool {
        // An iteration that matched nothing ends the loop.
        if (count > min and pos == iter_start) return false;
        const can_more = max == null or count < max.?;
        const again: Cont = .{
            .repeat = .{ .node = node, .min = min, .max = max, .greedy = greedy, .count = count + 1, .start = pos },
            .next = cont,
        };
        if (count < min) return m.run(@as(*const [1]Node, node), pos, &again);
        if (greedy) {
            if (can_more and m.run(@as(*const [1]Node, node), pos, &again)) return true;
            return m.resume_(pos, cont);
        }
        if (m.resume_(pos, cont)) return true;
        return can_more and m.run(@as(*const [1]Node, node), pos, &again);
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────────

fn expectMatch(pattern: []const u8, input: []const u8, want: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = (try matches(arena.allocator(), pattern, input)).?;
    if (got != want) {
        std.debug.print("/{s}/ on \"{s}\": expected {}, got {}\n", .{ pattern, input, want, got });
        return error.TestUnexpectedResult;
    }
}

test "classes, quantifiers, anchors" {
    try expectMatch("^[A-Z]{2}\\d{3}$", "AB123", true);
    try expectMatch("^[A-Z]{2}\\d{3}$", "ab123", false);
    try expectMatch("^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", "a@b.co", true);
    try expectMatch("^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", "a b@c.d", false);
    try expectMatch("colou?r", "my color", true);
    try expectMatch("^a.c$", "abc", true);
    try expectMatch("^a.c$", "a\nc", false);
    try expectMatch("^(cat|dog)s?$", "dogs", true);
    try expectMatch("^(?:ab)+$", "ababab", true);
    try expectMatch("^(?:ab)+$", "ababa", false);
    try expectMatch("^\\w+\\b", "hello world", true);
    try expectMatch("^a{2,}$", "aaaa", true);
    try expectMatch("^a{2,3}$", "aaaa", false);
    try expectMatch("^a+?b$", "aaab", true);
    try expectMatch("^(?=.*\\d)(?=.*[a-z]).{8,}$", "passw0rds", true);
    try expectMatch("^(?=.*\\d)(?=.*[a-z]).{8,}$", "password", false);
    try expectMatch("^(?!admin).*$", "admin1", false);
    try expectMatch("^[\\w.-]+$", "a.b-c_d", true);
    try expectMatch("^é+$", "éé", true);
    try expectMatch("x*", "", true);
    try expectMatch("^(a*)*$", "aaaa", true);
}

test "invalid patterns are reported, not crashed on" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?bool, null), try matches(arena.allocator(), "(", "x"));
    try std.testing.expectEqual(@as(?bool, null), try matches(arena.allocator(), "*a", "x"));
    try std.testing.expectEqual(@as(?bool, null), try matches(arena.allocator(), "[b-a]", "x"));
}

test "catastrophic backtracking gives up instead of hanging" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try matches(arena.allocator(), "^(a+)+$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab");
}
