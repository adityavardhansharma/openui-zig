//! Incremental editing (language.md, section 7).
//!
//! In edit mode the model answers with a patch, only the changed statements, and the
//! host merges it into the current program by name. The merge splits both texts with the
//! parser's own statement boundaries, so multi-line ternaries merge correctly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const ecma = @import("ecma.zig");
const expr_parser = @import("expr.zig");
const lexer = @import("lexer.zig");
const source = @import("source.zig");
const statements = @import("statements.zig");
const Node = ast.Node;

const Parsed = struct {
    id: []const u8,
    node: *const Node,
    raw: []const u8,
};

fn parseStatements(a: Allocator, input: []const u8) Allocator.Error![]const Parsed {
    const raws = try statements.split(a, try lexer.tokenize(a, input));
    const out = try a.alloc(Parsed, raws.len);
    for (raws, out) |r, *o| o.* = .{
        .id = r.id,
        .node = try expr_parser.parse(a, r.tokens),
        .raw = ecma.trimEnd(input[r.start..r.end]),
    };
    return out;
}

const RefCollector = struct {
    a: Allocator,
    out: *std.ArrayList([]const u8),
    failed: bool = false,

    pub fn visit(c: *RefCollector, node: *const Node) void {
        const name = switch (node.*) {
            .ref => |r| r,
            .runtime_ref => |r| r.name,
            else => return,
        };
        c.out.append(c.a, name) catch {
            c.failed = true;
        };
    }
};

/// Merges `patch` into `existing` and returns the merged program text.
///
/// A patch statement replaces the statement with its name or is appended; `name = null`
/// deletes it. Afterwards, statements `root` cannot reach are removed (state
/// declarations are always kept), unless there is no `root` statement. Only the fenced
/// part of a prose reply is merged.
pub fn merge(a: Allocator, existing: []const u8, patch: []const u8, root_id: []const u8) Allocator.Error![]const u8 {
    const old = try parseStatements(a, existing);
    const new = try parseStatements(a, try source.stripFences(a, patch));

    if (old.len == 0) {
        var parts: std.ArrayList([]const u8) = .empty;
        for (new) |s| try parts.append(a, s.raw);
        return std.mem.join(a, "\n", parts.items);
    }
    if (new.len == 0) return existing;

    var order: std.ArrayList([]const u8) = .empty;
    var text: std.StringHashMapUnmanaged([]const u8) = .empty;
    var trees: std.StringHashMapUnmanaged(*const Node) = .empty;

    for (old) |s| {
        if (!text.contains(s.id)) try order.append(a, s.id);
        try text.put(a, s.id, s.raw);
        try trees.put(a, s.id, s.node);
    }
    for (new) |s| {
        if (s.node.* == .null) {
            _ = text.remove(s.id);
            _ = trees.remove(s.id);
            for (order.items, 0..) |id, i| if (std.mem.eql(u8, id, s.id)) {
                _ = order.orderedRemove(i);
                break;
            };
            continue;
        }
        if (!text.contains(s.id)) try order.append(a, s.id);
        try text.put(a, s.id, s.raw);
        try trees.put(a, s.id, s.node);
    }

    // Remove what `root` cannot reach. With no root, nothing is removed.
    if (trees.get(root_id)) |_| {
        var reachable: std.StringHashMapUnmanaged(void) = .empty;
        var queue: std.ArrayList([]const u8) = .empty;
        try reachable.put(a, root_id, {});
        try queue.append(a, root_id);
        while (queue.pop()) |id| {
            const node = trees.get(id) orelse continue;
            var refs: std.ArrayList([]const u8) = .empty;
            var c: RefCollector = .{ .a = a, .out = &refs };
            node.walk(&c);
            if (c.failed) return error.OutOfMemory;
            for (refs.items) |r| {
                if (reachable.contains(r) or !trees.contains(r)) continue;
                try reachable.put(a, r, {});
                try queue.append(a, r);
            }
        }
        var i = order.items.len;
        while (i > 0) {
            i -= 1;
            const id = order.items[i];
            if (id.len > 0 and id[0] == '$') continue; // state declarations are kept
            if (!reachable.contains(id)) _ = order.orderedRemove(i);
        }
    }

    var parts: std.ArrayList([]const u8) = .empty;
    for (order.items) |id| if (text.get(id)) |t| try parts.append(a, t);
    return std.mem.join(a, "\n", parts.items);
}

test "replace, append, delete, and collect what root no longer reaches" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "root = Stack([a, b, c])\na = Text(\"A2\")\nb = Text(\"B\")\nc = Text(\"C\")",
        try merge(a, "root = Stack([a, b])\na = Text(\"A\")\nb = Text(\"B\")", "root = Stack([a, b, c])\na = Text(\"A2\")\nc = Text(\"C\")", "root"),
    );
    try std.testing.expectEqualStrings(
        "root = Stack([a])\n$x = 1\na = Text(\"A\")",
        try merge(a, "root = Stack([a, b, c])\n$x = 1\na = Text(\"A\")\nb = Text(\"B\")\nc = Text(\"C\")", "root = Stack([a])\nb = null", "root"),
    );
}
