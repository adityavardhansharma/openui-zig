//! The message protocol (prompt.md, section 7): marker lines a host stores a response
//! with.
//!
//!     ]]>openui:content?library=support%401.2.0
//!     root = Card([title])
//!     ]]>openui:context
//!     {"formState":{"note":"rush"}}
//!     ]]>openui:end
//!
//! The model never writes or sees these lines. The last `content` section wins (a
//! regenerated response is written after the cut-off one), a `context` or `end` before it
//! belongs to an earlier attempt, and while streaming a last line that may still become a
//! marker is held back so it never shows as content.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const prefix = "]]>openui:";

pub const Attribute = struct { key: []const u8, value: []const u8 };

pub const Message = struct {
    /// The body of the last `content` section, or the whole text when there is none.
    content: []const u8,
    /// The raw body of the `context` section after the winning content, if any.
    context: ?[]const u8 = null,
    /// The attributes of the winning `content` marker.
    attributes: []const Attribute = &.{},
    /// An `end` line follows the winning content: the stream finished.
    end: bool = false,

    pub fn attribute(m: Message, key: []const u8) ?[]const u8 {
        for (m.attributes) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
        return null;
    }
};

const Marker = struct { kind: []const u8, query: ?[]const u8 };

/// `^\]\]>openui:([a-z]+)(?:\?(.*))?$`
fn marker(line_in: []const u8) ?Marker {
    var line = line_in;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    var i: usize = 0;
    while (i < rest.len and rest[i] >= 'a' and rest[i] <= 'z') i += 1;
    if (i == 0) return null;
    if (i == rest.len) return .{ .kind = rest, .query = null };
    if (rest[i] != '?') return null;
    return .{ .kind = rest[0..i], .query = rest[i + 1 ..] };
}

/// `application/x-www-form-urlencoded` decoding (`+` is a space). Invalid escapes are
/// kept as written.
fn decode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, s, "%+") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try out.append(a, ' ');
        } else if (c == '%' and i + 2 < s.len) {
            const byte = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch {
                try out.append(a, c);
                continue;
            };
            try out.append(a, byte);
            i += 2;
        } else try out.append(a, c);
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return s;
    return out.items;
}

fn readAttributes(a: Allocator, query: ?[]const u8) Allocator.Error![]const Attribute {
    const q = query orelse return &.{};
    var out: std.ArrayList(Attribute) = .empty;
    var pairs = std.mem.splitScalar(u8, q, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const key = try decode(a, if (eq) |e| pair[0..e] else pair);
        if (key.len == 0) continue;
        const value = if (eq) |e| try decode(a, pair[e + 1 ..]) else "";
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.key, key)) {
                existing.value = value;
                break;
            }
        } else try out.append(a, .{ .key = key, .value = value });
    }
    return out.items;
}

/// True when `text` could still grow into `full` (`]]>openui:con` of `]]>openui:content`).
fn isPrefixOf(text: []const u8, full: []const u8) bool {
    return text.len <= full.len and std.mem.startsWith(u8, full, text);
}

/// Splits a stored message into its content, context, attributes, and end flag.
/// `streaming` holds back a last line that may be a marker cut mid-stream.
pub fn parse(a: Allocator, raw: []const u8, streaming: bool) Allocator.Error!Message {
    if (std.mem.indexOf(u8, raw, "]]>") == null) {
        const nl = std.mem.lastIndexOfScalar(u8, raw, '\n');
        const last = raw[if (nl) |n| n + 1 else 0..];
        if (streaming and last.len > 0 and isPrefixOf(last, prefix)) {
            var content = raw[0 .. nl orelse 0];
            if (content.len > 0 and content[content.len - 1] == '\r') content = content[0 .. content.len - 1];
            return .{ .content = content };
        }
        return .{ .content = raw };
    }

    // A regenerated response writes its content marker right after the cut-off text:
    // start it on its own line so the last content wins.
    var text: std.ArrayList(u8) = .empty;
    {
        var i: usize = 0;
        while (i < raw.len) {
            if (i > 0 and raw[i - 1] != '\n' and std.mem.startsWith(u8, raw[i..], prefix ++ "content")) {
                const after = raw[i + (prefix ++ "content").len ..];
                if (after.len == 0 or after[0] == '?' or after[0] == '\n' or std.mem.startsWith(u8, after, "\r\n")) {
                    try text.append(a, '\n');
                }
            }
            try text.append(a, raw[i]);
            i += 1;
        }
    }
    var body = text.items;
    // While streaming, hold back a mid-line `]]>openui:con` that may become a content line.
    if (streaming) {
        if (std.mem.lastIndexOf(u8, body, "]]>")) |at| {
            const tail = body[at..];
            const plausible = for (tail[3..]) |c| {
                if (!((c >= 'a' and c <= 'z') or c == ':')) break false;
            } else true;
            if (at > 0 and body[at - 1] != '\n' and plausible and isPrefixOf(tail, prefix ++ "content")) body = body[0..at];
        }
    }

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const last = lines.items[lines.items.len - 1];
    const held = streaming and last.len > 0 and (std.mem.startsWith(u8, last, prefix) or isPrefixOf(last, prefix));
    if (held) _ = lines.pop();

    const Section = struct { kind: ?[]const u8, query: ?[]const u8, lines: std.ArrayList([]const u8) };
    var sections: std.ArrayList(Section) = .empty;
    try sections.append(a, .{ .kind = null, .query = null, .lines = .empty });
    var end_at: ?usize = null;
    for (lines.items, 0..) |line, i| {
        const m = marker(line) orelse {
            try sections.items[sections.items.len - 1].lines.append(a, line);
            continue;
        };
        closeBody(&sections.items[sections.items.len - 1].lines);
        if (std.mem.eql(u8, m.kind, "end")) {
            end_at = sections.items.len - 1;
            if (i == lines.items.len - 2 and lines.items[i + 1].len == 0) break;
            continue;
        }
        try sections.append(a, .{ .kind = m.kind, .query = m.query, .lines = .empty });
    }
    if (held) closeBody(&sections.items[sections.items.len - 1].lines);

    // Last content wins; text before the first marker is content only when there is none.
    var win: usize = 0;
    var ctx: ?usize = null;
    for (sections.items, 0..) |s, i| {
        const kind = s.kind orelse continue;
        if (std.mem.eql(u8, kind, "content")) win = i;
        if (std.mem.eql(u8, kind, "context")) ctx = i;
    }
    const winner = sections.items[win];
    return .{
        .content = try std.mem.join(a, "\n", winner.lines.items),
        .context = if (ctx) |c| (if (c > win) try std.mem.join(a, "\n", sections.items[c].lines.items) else null) else null,
        .attributes = try readAttributes(a, winner.query),
        // Like context, an `end` before the winning content belongs to an earlier attempt.
        .end = if (end_at) |e| e >= win else false,
    };
}

/// The newline (and its `\r`) before a marker is not part of the body.
fn closeBody(body: *std.ArrayList([]const u8)) void {
    if (body.items.len == 0) return;
    const last = &body.items[body.items.len - 1];
    if (last.len > 0 and last.*[last.len - 1] == '\r') last.* = last.*[0 .. last.len - 1];
}

/// `encodeURIComponent` plus the extra escapes of `URLSearchParams`, with spaces as `+`.
fn encode(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '*') {
            try w.writeByte(c);
        } else if (c == ' ') {
            try w.writeByte('+');
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}

/// Writes a stored message with its marker lines.
pub fn write(w: *std.Io.Writer, content: []const u8, context: ?[]const u8, attributes: []const Attribute, end: bool) std.Io.Writer.Error!void {
    try w.writeAll(prefix ++ "content");
    for (attributes, 0..) |attr, i| {
        try w.writeByte(if (i == 0) '?' else '&');
        try encode(w, attr.key);
        try w.writeByte('=');
        try encode(w, attr.value);
    }
    try w.writeByte('\n');
    try w.writeAll(content);
    if (context) |c| {
        try w.writeAll("\n" ++ prefix ++ "context\n");
        try w.writeAll(c);
    }
    if (end) try w.writeAll("\n" ++ prefix ++ "end");
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "content, context, attributes, end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(),
        \\]]>openui:content?library=support%401.2.0&x=a+b
        \\root = Card([title])
        \\]]>openui:context
        \\{"formState":{}}
        \\]]>openui:end
    , false);
    try testing.expectEqualStrings("root = Card([title])", m.content);
    try testing.expectEqualStrings("{\"formState\":{}}", m.context.?);
    try testing.expectEqualStrings("support@1.2.0", m.attribute("library").?);
    try testing.expectEqualStrings("a b", m.attribute("x").?);
    try testing.expect(m.end);
}

test "the last content wins, including a retry written mid-line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "]]>openui:content\nroot = Card([a\n]]>openui:end\ncut off]]>openui:content\nroot = Card([])", false);
    try testing.expectEqualStrings("root = Card([])", m.content);
    try testing.expect(!m.end);
}

test "a partial marker is held back while streaming" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("root = A()", (try parse(a, "root = A()\n]]>open", true)).content);
    try testing.expectEqualStrings("root = A()\n]]>open", (try parse(a, "root = A()\n]]>open", false)).content);
    try testing.expectEqualStrings("x = 1", (try parse(a, "]]>openui:content\nx = 1\n]]>openui:con", true)).content);
    try testing.expectEqualStrings("plain text", (try parse(a, "plain text", true)).content);
}

test "write then parse round trips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try write(&aw.writer, "root = A()", "{}", &.{.{ .key = "library", .value = "x@1 2" }}, true);
    try testing.expectEqualStrings("]]>openui:content?library=x%401+2\nroot = A()\n]]>openui:context\n{}\n]]>openui:end", aw.written());
    const m = try parse(arena.allocator(), aw.written(), false);
    try testing.expectEqualStrings("x@1 2", m.attribute("library").?);
}
