//! The batch and streaming parsers (language.md, sections 2 and 4).
//!
//! `parse` reads a whole response. `StreamParser` reads one a chunk at a time and gives
//! a valid result after every chunk: completed statements are parsed once and never
//! change, the pending tail is parsed again after implicit closing, and at stream end
//! the result equals a batch parse of the full text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const ecma = @import("ecma.zig");
const errors = @import("errors.zig");
const eval = @import("eval.zig");
const expr_parser = @import("expr.zig");
const lexer = @import("lexer.zig");
const library = @import("library.zig");
const materialize = @import("materialize.zig");
const schema = @import("schema.zig");
const source = @import("source.zig");
const statements = @import("statements.zig");
const value_mod = @import("value.zig");
const Node = ast.Node;
const Value = value_mod.Value;
const Field = value_mod.Field;
const Element = value_mod.Element;
const Library = library.Library;

pub const StatementKind = enum { value, state, query, mutation };

pub const Statement = struct {
    id: []const u8,
    kind: StatementKind,
    /// The right-hand side: a value, a state default, or the Query/Mutation call.
    expr: *const Node,
};

pub const QueryStatement = struct {
    id: []const u8,
    tool: ?*const Node,
    args: ?*const Node,
    defaults: ?*const Node,
    refresh: ?*const Node,
    /// The `$variables` its arguments read: a change runs it again.
    deps: []const []const u8,
    /// The queries whose results its tool name or arguments read.
    wait_for: []const []const u8,
};

pub const MutationStatement = struct {
    id: []const u8,
    tool: ?*const Node,
    args: ?*const Node,
};

pub const ParseResult = struct {
    /// The materialized entry, when it is a component.
    root: ?*Element = null,
    /// The entry, when it only gives a component at run time (`$dark ? A : B`).
    root_expression: ?*const Node = null,
    /// The input ended inside an unclosed string or bracket.
    incomplete: bool = true,
    unresolved: []const []const u8 = &.{},
    orphaned: []const []const u8 = &.{},
    statement_count: usize = 0,
    errors: []const errors.Error = &.{},
    /// State defaults, in declaration order (undeclared `$names` read as null).
    state: []const Field = &.{},
    queries: []const QueryStatement = &.{},
    mutations: []const MutationStatement = &.{},
    /// Every statement after deduplication, in program order.
    statements: []const Statement = &.{},

    pub fn query(r: *const ParseResult, id: []const u8) ?*const QueryStatement {
        for (r.queries) |*q| if (std.mem.eql(u8, q.id, id)) return q;
        return null;
    }

    pub fn mutation(r: *const ParseResult, id: []const u8) ?*const MutationStatement {
        for (r.mutations) |*m| if (std.mem.eql(u8, m.id, id)) return m;
        return null;
    }

    pub fn stateDefault(r: *const ParseResult, name: []const u8) ?Value {
        for (r.state) |f| if (std.mem.eql(u8, f.key, name)) return f.value;
        return null;
    }

    /// True when the page cannot render (a fatal error).
    pub fn isFatal(r: *const ParseResult) bool {
        for (r.errors) |e| if (e.isFatal()) return true;
        return false;
    }
};

pub const StatementMap = std.StringArrayHashMapUnmanaged(Statement);

fn classify(raw: statements.RawStatement, node: *const Node) Statement {
    if (node.* == .comp and std.mem.eql(u8, node.comp.name, "Query"))
        return .{ .id = raw.id, .kind = .query, .expr = node };
    if (node.* == .comp and std.mem.eql(u8, node.comp.name, "Mutation"))
        return .{ .id = raw.id, .kind = .mutation, .expr = node };
    if (raw.id_tag == .state_var) return .{ .id = raw.id, .kind = .state, .expr = node };
    return .{ .id = raw.id, .kind = .value, .expr = node };
}

/// A call to a library component: not an `@` function, a built-in, Query or Mutation.
fn isComponentCall(node: *const Node) bool {
    return node.* == .comp and !node.comp.is_fn and !builtins.isBuiltin(node.comp.name) and !builtins.isReservedCall(node.comp.name);
}

const Entry = struct { id: []const u8, fallback: bool };

/// The entry: `root`, else the first value statement calling the library's root.
fn pickEntry(stmts: *const StatementMap, root_name: ?[]const u8) ?Entry {
    if (stmts.contains("root")) return .{ .id = "root", .fallback = false };
    const name = root_name orelse return null;
    for (stmts.values()) |s| {
        if (s.kind == .value and isComponentCall(s.expr) and std.mem.eql(u8, s.expr.comp.name, name))
            return .{ .id = s.id, .fallback = true };
    }
    return null;
}

fn resolvesToComponentCall(start: *const Node, syms: *const std.StringArrayHashMapUnmanaged(*const Node), a: Allocator) Allocator.Error!bool {
    var node = start;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    while (node.* == .ref and !seen.contains(node.ref)) {
        try seen.put(a, node.ref, {});
        node = syms.get(node.ref) orelse return false;
    }
    return isComponentCall(node);
}

const Collector = struct {
    arena: Allocator,
    names: std.ArrayList([]const u8) = .empty,
    kind: enum { state, query_reads, component, builtin_only },
    found: bool = false,
    failed: bool = false,

    pub fn visit(c: *Collector, node: *const Node) void {
        switch (c.kind) {
            .state => if (node.* == .state_ref) c.add(node.state_ref),
            .query_reads => if (node.* == .runtime_ref and node.runtime_ref.kind == .query) c.add(node.runtime_ref.name),
            .component => if (isComponentCall(node)) {
                c.found = true;
            },
            .builtin_only => if (node.* == .comp and builtins.function(node.comp.name) == null) {
                c.found = true;
            },
        }
    }

    fn add(c: *Collector, name: []const u8) void {
        for (c.names.items) |n| if (std.mem.eql(u8, n, name)) return;
        c.names.append(c.arena, name) catch {
            c.failed = true;
        };
    }

    fn done(c: *Collector) Allocator.Error![]const []const u8 {
        if (c.failed) return error.OutOfMemory;
        return c.names.items;
    }
};

fn stateRefsOf(a: Allocator, nodes: []const ?*const Node) Allocator.Error![]const []const u8 {
    var c: Collector = .{ .arena = a, .kind = .state };
    for (nodes) |n| if (n) |node| node.walk(&c);
    return c.done();
}

fn queryReadsOf(a: Allocator, nodes: []const ?*const Node) Allocator.Error![]const []const u8 {
    var c: Collector = .{ .arena = a, .kind = .query_reads };
    for (nodes) |n| if (n) |node| node.walk(&c);
    return c.done();
}

fn containsComponent(node: *const Node) bool {
    var c: Collector = .{ .arena = undefined, .kind = .component };
    node.walk(&c);
    return c.found;
}

fn onlyBuiltinFunctions(node: *const Node) bool {
    var c: Collector = .{ .arena = undefined, .kind = .builtin_only };
    node.walk(&c);
    return !c.found;
}

/// Reads state defaults declared above (an ordered list of fields).
const DeclaredScope = struct {
    declared: *const std.ArrayList(Field),

    fn getState(ptr: ?*anyopaque, name: []const u8) Value {
        const self: *const DeclaredScope = @ptrCast(@alignCast(ptr.?));
        for (self.declared.items) |f| if (std.mem.eql(u8, f.key, name)) return f.value;
        return .null;
    }

    fn resolveRef(_: ?*anyopaque, _: []const u8) Value {
        return .null;
    }
};

/// A state default is evaluated once, with the defaults declared above it; query
/// results and library calls read as null.
fn stateDefault(a: Allocator, lib: *const Library, v: Value, declared: *const std.ArrayList(Field)) Allocator.Error!Value {
    switch (v) {
        .expr => |node| {
            if (!onlyBuiltinFunctions(node)) return .null;
            var scope: DeclaredScope = .{ .declared = declared };
            const ctx: eval.Context = .{ .arena = a, .lib = lib, .scope = .{
                .ptr = @ptrCast(&scope),
                .get_state = DeclaredScope.getState,
                .resolve_ref = DeclaredScope.resolveRef,
            } };
            return eval.evaluate(&ctx, node);
        },
        .array => |items| {
            const out = try a.alloc(Value, items.len);
            for (items, out) |item, *o| o.* = try stateDefault(a, lib, item, declared);
            return .{ .array = out };
        },
        .object => |fields| {
            const out = try a.alloc(Field, fields.len);
            for (fields, out) |f, *o| o.* = .{ .key = f.key, .value = try stateDefault(a, lib, f.value, declared) };
            return .{ .object = out };
        },
        else => return v,
    }
}

/// Queries that read each other's results (a query reading itself included), in
/// statement order. Each cycle is reported once.
fn findQueryCycles(a: Allocator, queries: []const QueryStatement) Allocator.Error![]const []const []const u8 {
    var cycles: std.ArrayList([]const []const u8) = .empty;
    var done: std.StringHashMapUnmanaged(void) = .empty;
    var path: std.ArrayList([]const u8) = .empty;

    const Search = struct {
        a: Allocator,
        queries: []const QueryStatement,
        cycles: *std.ArrayList([]const []const u8),
        done: *std.StringHashMapUnmanaged(void),
        path: *std.ArrayList([]const u8),

        fn indexOf(s: @This(), id: []const u8) ?usize {
            for (s.queries, 0..) |q, i| if (std.mem.eql(u8, q.id, id)) return i;
            return null;
        }

        fn visit(s: @This(), id: []const u8) Allocator.Error!void {
            try s.path.append(s.a, id);
            const q = s.queries[s.indexOf(id).?];
            for (q.wait_for) |dep| {
                const at = for (s.path.items, 0..) |p, i| {
                    if (std.mem.eql(u8, p, dep)) break i;
                } else null;
                if (at) |i| {
                    const members = try s.a.dupe([]const u8, s.path.items[i..]);
                    std.sort.insertion([]const u8, members, s, struct {
                        fn lt(ctx: @TypeOf(s), x: []const u8, y: []const u8) bool {
                            return ctx.indexOf(x).? < ctx.indexOf(y).?;
                        }
                    }.lt);
                    try s.cycles.append(s.a, members);
                } else if (s.indexOf(dep) != null and !s.done.contains(dep)) {
                    try s.visit(dep);
                }
            }
            _ = s.path.pop();
            try s.done.put(s.a, id, {});
        }
    };
    const search: Search = .{ .a = a, .queries = queries, .cycles = &cycles, .done = &done, .path = &path };
    for (queries) |q| if (!done.contains(q.id)) try search.visit(q.id);
    return cycles.items;
}

/// A `$name` at the very end of streamed text, which may still be growing (`$d` of
/// `$dishes`): it is not auto-declared from the statements that are still pending.
pub const PartialRef = struct {
    name: []const u8,
    pending: []const []const u8,
};

/// Builds a parse result from the program's statements.
pub fn buildResult(
    a: Allocator,
    lib: *const Library,
    stmts: *const StatementMap,
    incomplete: bool,
    statement_count: usize,
    partial_ref: ?PartialRef,
) Allocator.Error!ParseResult {
    const entry = pickEntry(stmts, lib.root);

    var syms: std.StringArrayHashMapUnmanaged(*const Node) = .empty;
    var unreached: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (stmts.values()) |s| {
        try syms.put(a, s.id, s.expr);
        if (entry != null and std.mem.eql(u8, s.id, entry.?.id)) continue;
        if (s.kind == .value) try unreached.put(a, s.id, {});
    }

    var error_list: std.ArrayList(errors.Error) = .empty;
    var ctx: materialize.Ctx = .{
        .arena = a,
        .lib = lib,
        .syms = &syms,
        .reporter = .{ .arena = a, .list = &error_list, .lib = lib, .partial = incomplete, .statement_id = if (entry) |e| e.id else null },
        .unreached = &unreached,
    };

    var root: ?*Element = null;
    var root_expression: ?*const Node = null;
    if (entry) |e| {
        const v = try materialize.materializeValue(&ctx, syms.get(e.id).?);
        switch (v) {
            .element => |el| root = try materialize.withStatementId(a, el, e.id),
            .expr => |node| if (containsComponent(node)) {
                root_expression = node;
            },
            else => {},
        }
    }

    // State defaults, queries and mutations.
    var declared: std.ArrayList(Field) = .empty;
    var queries: std.ArrayList(QueryStatement) = .empty;
    var mutations: std.ArrayList(MutationStatement) = .empty;
    for (stmts.values()) |s| {
        switch (s.kind) {
            .value => {},
            .state => {
                const prev = ctx.reporter.statement_id;
                defer ctx.reporter.statement_id = prev;
                const materialized = try materialize.materializeValue(&ctx, s.expr);
                const v = try stateDefault(a, lib, materialized, &declared);
                const existing = for (declared.items) |*f| {
                    if (std.mem.eql(u8, f.key, s.id)) break f;
                } else null;
                if (existing) |f| f.value = v else try declared.append(a, .{ .key = s.id, .value = v });
            },
            .query, .mutation => {
                const prev = ctx.reporter.statement_id;
                ctx.reporter.statement_id = s.id;
                defer ctx.reporter.statement_id = prev;
                const raw_args = s.expr.comp.args;
                const args = try a.alloc(*const Node, raw_args.len);
                for (raw_args, args) |arg, *o| o.* = try materialize.materializeExpr(&ctx, arg);
                const at = struct {
                    fn f(list: []const *const Node, i: usize) ?*const Node {
                        return if (i < list.len) list[i] else null;
                    }
                }.f;
                if (s.kind == .query) {
                    try queries.append(a, .{
                        .id = s.id,
                        .tool = at(args, 0),
                        .args = at(args, 1),
                        .defaults = at(args, 2),
                        .refresh = at(args, 3),
                        .deps = try stateRefsOf(a, &.{at(args, 1)}),
                        .wait_for = try queryReadsOf(a, &.{ at(args, 0), at(args, 1) }),
                    });
                } else {
                    try mutations.append(a, .{ .id = s.id, .tool = at(args, 0), .args = at(args, 1) });
                }
            },
        }
    }

    // Queries that read each other's results can never run first.
    for (try findQueryCycles(a, queries.items)) |cycle| {
        const prev = ctx.reporter.statement_id;
        defer ctx.reporter.statement_id = prev;
        ctx.reporter.statement_id = cycle[0];
        try ctx.reporter.report("Query", "", .{ .query_cycle = try std.mem.join(a, ", ", cycle) });
    }

    // An undeclared `$name` is declared with the default null.
    for (stmts.values()) |s| {
        const nodes: []const ?*const Node = switch (s.kind) {
            .value, .state => &.{s.expr},
            .query, .mutation => blk: {
                const out = try a.alloc(?*const Node, s.expr.comp.args.len);
                for (s.expr.comp.args, out) |arg, *o| o.* = arg;
                break :blk out;
            },
        };
        for (try stateRefsOf(a, nodes)) |dep| {
            if (partial_ref) |p| if (std.mem.eql(u8, dep, p.name)) {
                const pending = for (p.pending) |id| {
                    if (std.mem.eql(u8, id, s.id)) break true;
                } else false;
                if (pending) continue;
            };
            for (declared.items) |f| {
                if (std.mem.eql(u8, f.key, dep)) break;
            } else try declared.append(a, .{ .key = dep, .value = .null });
        }
    }

    // The entry check reads as a stream-end check: streaming consumers hold errors back.
    ctx.reporter.statement_id = if (entry) |e| e.id else null;
    const root_component = lib.root orelse "";
    if (entry == null) {
        try ctx.reporter.report(root_component, "", .{ .no_root = .missing });
    } else if (root == null and root_expression == null and !try resolvesToComponentCall(syms.get(entry.?.id).?, &syms, a)) {
        try ctx.reporter.report(root_component, "", .{ .no_root = .not_component });
    } else if (entry.?.fallback) {
        try ctx.reporter.report(root_component, "", .{ .no_root = if (root != null) .fallback else .missing });
    }

    return .{
        .root = root,
        .root_expression = root_expression,
        .incomplete = incomplete,
        .unresolved = ctx.unresolved.items,
        // With no entry nothing is reachable; `no-root` alone describes the problem.
        .orphaned = if (entry != null) unreached.keys() else &.{},
        .statement_count = statement_count,
        .errors = error_list.items,
        .state = declared.items,
        .queries = queries.items,
        .mutations = mutations.items,
        .statements = stmts.values(),
    };
}

/// Splits prepared text into statements and adds them to `map` (a later definition of a
/// name replaces the earlier one in place). Returns the number of statements read.
fn addStatements(a: Allocator, map: *StatementMap, text: []const u8) Allocator.Error!usize {
    const raws = try statements.split(a, try lexer.tokenize(a, text));
    for (raws) |raw| {
        const node = try expr_parser.parse(a, raw.tokens);
        try map.put(a, raw.id, classify(raw, node));
    }
    return raws.len;
}

/// Parses a complete response. Everything in the result is allocated in `arena`.
pub fn parse(arena: Allocator, lib: *const Library, input: []const u8) Allocator.Error!ParseResult {
    const prepared = try source.preprocess(arena, input);
    if (prepared.len == 0) return .{};
    const closed = try statements.autoClose(arena, prepared);
    var map: StatementMap = .empty;
    const count = try addStatements(arena, &map, closed.text);
    if (count == 0) return .{ .incomplete = closed.incomplete };
    return buildResult(arena, lib, &map, closed.incomplete, map.count(), null);
}

/// Reads a response a chunk at a time (section 4).
///
/// A `ParseResult` returned by `push`, `set`, or `result` stays valid until the next
/// call on the parser.
pub const StreamParser = struct {
    gpa: Allocator,
    lib: *const Library,
    /// The raw text received so far.
    buf: std.ArrayList(u8) = .empty,
    /// `buf` after source preparation (fences and comments removed).
    cleaned: std.ArrayList(u8) = .empty,
    /// How far into `cleaned` statements are complete.
    completed_end: usize = 0,
    completed: StatementMap = .empty,
    completed_count: usize = 0,
    /// Completed statements and their trees.
    stmt_arena: std.heap.ArenaAllocator,
    /// The latest result.
    result_arena: std.heap.ArenaAllocator,
    /// The host ended the stream: the next chunk starts a new one.
    ended: bool = false,

    pub fn init(gpa: Allocator, lib: *const Library) StreamParser {
        return .{ .gpa = gpa, .lib = lib, .stmt_arena = .init(gpa), .result_arena = .init(gpa) };
    }

    pub fn deinit(p: *StreamParser) void {
        p.buf.deinit(p.gpa);
        p.cleaned.deinit(p.gpa);
        p.stmt_arena.deinit();
        p.result_arena.deinit();
        p.* = undefined;
    }

    /// Forgets everything: the next chunk starts a new stream.
    pub fn reset(p: *StreamParser) void {
        p.buf.clearRetainingCapacity();
        p.resetCompleted();
        p.ended = false;
    }

    fn resetCompleted(p: *StreamParser) void {
        p.cleaned.clearRetainingCapacity();
        p.completed_end = 0;
        p.completed = .empty;
        p.completed_count = 0;
        _ = p.stmt_arena.reset(.retain_capacity);
    }

    /// The text received so far.
    pub fn text(p: *const StreamParser) []const u8 {
        return p.buf.items;
    }

    /// Adds a chunk. `complete` marks the end of the stream.
    pub fn push(p: *StreamParser, chunk: []const u8, complete: bool) Allocator.Error!ParseResult {
        if (p.ended) p.reset();
        try p.buf.appendSlice(p.gpa, chunk);
        return p.result(complete);
    }

    /// Sets the whole text so far: pushes only what was appended, or starts over when the
    /// text was replaced.
    pub fn set(p: *StreamParser, full: []const u8, complete: bool) Allocator.Error!ParseResult {
        if (p.ended or full.len < p.buf.items.len or !std.mem.startsWith(u8, full, p.buf.items)) p.reset();
        try p.buf.appendSlice(p.gpa, full[p.buf.items.len..]);
        return p.result(complete);
    }

    /// Recomputes `cleaned`. When the completed prefix is no longer a prefix (a fence
    /// opener arrived), the cache is discarded (section 4, rule 4).
    fn refreshCleaned(p: *StreamParser, scratch: Allocator) Allocator.Error!void {
        const next = try source.preprocess(scratch, completeUtf8(p.buf.items));
        if (!std.mem.startsWith(u8, next, p.cleaned.items[0..p.completed_end])) p.resetCompleted();
        p.cleaned.clearRetainingCapacity();
        try p.cleaned.appendSlice(p.gpa, next);
    }

    /// Adds statements completed since the last scan; returns where the pending one starts.
    fn scanCompleted(p: *StreamParser) Allocator.Error!usize {
        const s = p.cleaned.items;
        var depth: u32 = 0;
        var ternary: u32 = 0;
        var quote: u8 = 0;
        var escaped = false;
        var stmt_start = p.completed_end;
        var i = p.completed_end;
        while (i < s.len) : (i += 1) {
            const c = s[i];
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
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                '?' => if (depth == 0) {
                    ternary += 1;
                },
                ':' => if (depth == 0 and ternary > 0) {
                    ternary -= 1;
                },
                '\n' => if (depth == 0 and ternary == 0) {
                    // A ternary continues when the next line starts with `?` (or `:`
                    // while one is open). The next line must have arrived to know.
                    var peek = i + 1;
                    while (peek < s.len and (s[peek] == ' ' or s[peek] == '\t' or s[peek] == '\r' or s[peek] == '\n')) peek += 1;
                    if (peek < s.len and (s[peek] == '?' or (s[peek] == ':' and ternary > 0))) continue;
                    const stmt = ecma.trim(s[stmt_start..i]);
                    if (stmt.len > 0) {
                        const a = p.stmt_arena.allocator();
                        p.completed_count += try addStatements(a, &p.completed, try a.dupe(u8, stmt));
                    }
                    stmt_start = i + 1;
                    p.completed_end = i + 1;
                },
                else => {},
            }
        }
        return stmt_start;
    }

    /// The result for the text so far. `complete` ends the stream: the pending tail is
    /// finalized and a redefinition in it wins.
    pub fn result(p: *StreamParser, complete: bool) Allocator.Error!ParseResult {
        _ = p.result_arena.reset(.retain_capacity);
        const a = p.result_arena.allocator();
        if (complete) p.ended = true;

        try p.refreshCleaned(a);
        const pending_start = try p.scanCompleted();
        const pending = ecma.trim(p.cleaned.items[pending_start..]);

        if (pending.len == 0) {
            if (p.completed_count == 0) return .{};
            return buildResult(a, p.lib, &p.completed, false, p.completed_count, null);
        }

        const closed = try statements.autoClose(a, try a.dupe(u8, pending));
        const raws = try statements.split(a, try lexer.tokenize(a, closed.text));
        if (raws.len == 0) {
            if (p.completed_count == 0) return .{ .incomplete = closed.incomplete };
            return buildResult(a, p.lib, &p.completed, closed.incomplete, p.completed_count, null);
        }

        // New names render progressively; a completed name is replaced only by a pending
        // statement that needed no implicit closing, or at stream end.
        var all = try p.completed.clone(a);
        var pending_ids: std.ArrayList([]const u8) = .empty;
        for (raws) |raw| {
            if (!complete and closed.incomplete and p.completed.contains(raw.id)) continue;
            const node = try expr_parser.parse(a, raw.tokens);
            try all.put(a, raw.id, classify(raw, node));
            try pending_ids.append(a, raw.id);
        }

        return buildResult(a, p.lib, &all, closed.incomplete, p.completed_count + raws.len, if (complete) null else partialRef(p.buf.items, pending, pending_ids.items));
    }
};

/// `text` without an incomplete UTF-8 sequence at its end. A network chunk may end in
/// the middle of a character; its bytes wait for the next chunk instead of reaching the
/// parser as garbage.
pub fn completeUtf8(text: []const u8) []const u8 {
    var i = text.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        const b = text[i];
        if (b & 0xC0 == 0x80) continue; // a continuation byte
        const need = std.unicode.utf8ByteSequenceLength(b) catch return text;
        return if (need > back) text[0..i] else text;
    }
    return text;
}

/// The `$name` ending the raw text, unless the same name already appears in full
/// earlier in the pending statement.
fn partialRef(raw: []const u8, pending: []const u8, pending_ids: []const []const u8) ?PartialRef {
    var start = raw.len;
    while (start > 0 and (std.ascii.isAlphanumeric(raw[start - 1]) or raw[start - 1] == '_')) start -= 1;
    if (start == 0 or raw[start - 1] != '$' or start == raw.len) return null;
    const tail = raw[start - 1 ..];
    if (!std.mem.endsWith(u8, pending, tail)) return null;
    const before = pending[0 .. pending.len - tail.len];
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, before, i, tail)) |at| : (i = at + 1) {
        const after = at + tail.len;
        if (after >= before.len or !(std.ascii.isAlphanumeric(before[after]) or before[after] == '_')) return null;
    }
    return .{ .name = tail, .pending = pending_ids };
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the worked streamed example renders a valid page after every chunk" {
    var lib = try Library.fromSpecJson(testing.allocator, library.test_spec);
    defer lib.deinit();
    var p: StreamParser = .init(testing.allocator, &lib);
    defer p.deinit();

    var r = try p.push("root = Stack([a, b])\na = Butt", false);
    try testing.expect(r.root != null);
    r = try p.push("on(\"Go\")\nb = Button(\"St", false);
    try testing.expectEqual(@as(usize, 2), r.root.?.prop("children").?.array.len);
    r = try p.push("op\")\n", true);
    try testing.expectEqualStrings("Stop", r.root.?.prop("children").?.array[1].element.prop("label").?.string);
    try testing.expectEqual(@as(usize, 0), r.errors.len);
}

test "a pending statement that needed closing never replaces a completed one" {
    var lib = try Library.fromSpecJson(testing.allocator, library.test_spec);
    defer lib.deinit();
    var p: StreamParser = .init(testing.allocator, &lib);
    defer p.deinit();
    _ = try p.push("root = Stack([a])\na = Button(\"one\")\na = Button(\"tw", false);
    var r = try p.result(false);
    try testing.expectEqualStrings("one", r.root.?.prop("children").?.array[0].element.prop("label").?.string);
    r = try p.push("o\")", true);
    try testing.expectEqualStrings("two", r.root.?.prop("children").?.array[0].element.prop("label").?.string);
}

test "a chunk that ends inside a UTF-8 character waits for the rest" {
    try testing.expectEqualStrings("a", completeUtf8("a\xc3"));
    try testing.expectEqualStrings("aé", completeUtf8("aé"));
    try testing.expectEqualStrings("a", completeUtf8("a\xf0\x9f\x98"));
    var lib = try Library.fromSpecJson(testing.allocator, library.test_spec);
    defer lib.deinit();
    var p: StreamParser = .init(testing.allocator, &lib);
    defer p.deinit();
    var r = try p.push("root = Stack([Button(\"caf\xc3", false);
    try testing.expectEqualStrings("caf", r.root.?.prop("children").?.array[0].element.prop("label").?.string);
    r = try p.push("\xa9\")])", true);
    try testing.expectEqualStrings("café", r.root.?.prop("children").?.array[0].element.prop("label").?.string);
}

test "a growing $name at the end is not auto-declared" {
    var lib = try Library.fromSpecJson(testing.allocator, library.test_spec);
    defer lib.deinit();
    var p: StreamParser = .init(testing.allocator, &lib);
    defer p.deinit();
    const r = try p.push("root = Stack([Input(\"q\", $qu", false);
    try testing.expectEqual(@as(usize, 0), r.state.len);
}
