//! The headless runtime: one per rendered message.
//!
//! It owns the streaming parser, the state store, form fields, queries, mutations, and
//! action plans, and every gate between them (interactive features wait for the stream to
//! end, section 4 rule 6). A renderer draws `tree()` and calls back with clicks
//! (`triggerAction`) and typing (`setField`, `setBinding`). It never draws anything.
//!
//! Tools are asynchronous without async: the runtime hands the host a `ToolRequest`, and
//! the host answers with `completeTool`, right away or later from its own event loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const errors = @import("errors.zig");
const eval = @import("eval.zig");
const library = @import("library.zig");
const message = @import("message.zig");
const parser = @import("parser.zig");
const store_mod = @import("store.zig");
const value_mod = @import("value.zig");
const Node = ast.Node;
const Value = value_mod.Value;
const Field = value_mod.Field;
const Element = value_mod.Element;
const Step = value_mod.Step;
const Library = library.Library;
const Store = store_mod.Store;

pub const ToolRequest = struct {
    id: u64,
    tool: []const u8,
    /// The evaluated arguments object; valid during the `call`.
    args: Value,
};

pub const ToolResult = union(enum) {
    ok: Value,
    /// The tool does not exist; the names of the tools that do, for the hint.
    not_found: []const []const u8,
    /// The tool failed.
    failed: []const u8,
    /// An MCP tool returned an error result.
    mcp_error: []const u8,
};

pub const ToolProvider = struct {
    ptr: ?*anyopaque = null,
    /// Starts a call; answer with `Runtime.completeTool(request.id, result)`, inside this
    /// call or later. Copy anything from `request` you need after returning.
    call: *const fn (ptr: ?*anyopaque, rt: *Runtime, request: ToolRequest) void,
};

/// A host event (language.md, section 6.3).
pub const ActionEvent = struct {
    type: []const u8,
    human_friendly_message: []const u8,
    params: Value,
    form_name: ?[]const u8 = null,
    form_state: ?Value = null,

    pub fn writeJson(e: ActionEvent, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"type\":");
        try std.json.Stringify.encodeJsonString(e.type, .{}, w);
        try w.writeAll(",\"humanFriendlyMessage\":");
        try std.json.Stringify.encodeJsonString(e.human_friendly_message, .{}, w);
        try w.writeAll(",\"params\":");
        try e.params.writeJson(w);
        if (e.form_name) |n| {
            try w.writeAll(",\"formName\":");
            try std.json.Stringify.encodeJsonString(n, .{}, w);
        }
        if (e.form_state) |s| {
            try w.writeAll(",\"formState\":");
            try s.writeJson(w);
        }
        try w.writeByte('}');
    }
};

pub const ActionHandler = struct {
    ptr: ?*anyopaque = null,
    /// The event and its values are valid during the call.
    call: *const fn (ptr: ?*anyopaque, event: *const ActionEvent) void,
};

pub const Options = struct {
    tools: ?ToolProvider = null,
    on_action: ?ActionHandler = null,
};

pub const MutationStatus = enum { idle, loading, success, @"error" };

/// Owned strings and values with one lifetime.
const Owned = struct {
    arena: std.heap.ArenaAllocator,

    fn init(gpa: Allocator) Owned {
        return .{ .arena = .init(gpa) };
    }

    fn a(o: *Owned) Allocator {
        return o.arena.allocator();
    }
};

const QueryEntry = struct {
    mem: Owned,
    tool: []const u8,
    args: Value,
    defaults: Value,
    cache_key: []const u8,
    prev_key: ?[]const u8 = null,
    loading: bool = false,
    ever_fetched: bool = false,
    waiting: bool = false,
    needs_refetch: bool = false,
    refresh_ms: u64 = 0,
    next_due_ns: ?i128 = null,
    err: ?errors.Error = null,

    fn deinit(q: *QueryEntry) void {
        q.mem.arena.deinit();
    }
};

const CacheEntry = struct {
    /// The map key, owned by the entry (allocated with the runtime's allocator).
    key: []const u8,
    /// Holds `data`; replaced per result.
    mem: Owned,
    data: ?Value = null,
    in_flight: bool = false,
    failed: bool = false,
};

const MutationEntry = struct {
    /// Holds `tool`, for the entry's lifetime.
    mem: Owned,
    /// Holds the latest outcome (`data`, `err_message`, `err`); replaced per run.
    result_mem: Owned,
    tool: []const u8,
    status: MutationStatus = .idle,
    data: Value = .null,
    err_message: Value = .null,
    err: ?errors.Error = null,

    fn init(gpa: Allocator, tool: []const u8) Allocator.Error!MutationEntry {
        var m: MutationEntry = .{ .mem = .init(gpa), .result_mem = .init(gpa), .tool = "" };
        m.tool = try m.mem.a().dupe(u8, tool);
        return m;
    }

    fn deinit(m: *MutationEntry) void {
        m.mem.arena.deinit();
        m.result_mem.arena.deinit();
    }
};

/// An action plan being run; kept while it waits on a mutation.
const PlanRun = struct {
    mem: Owned,
    steps: []const Step,
    next: usize = 0,
    form_name: ?[]const u8,
};

const Pending = union(enum) {
    query: struct { statement: []const u8, key: []const u8 },
    mutation: struct { statement: []const u8, plan: ?*PlanRun = null },
};

pub const Runtime = struct {
    gpa: Allocator,
    lib: *const Library,
    options: Options,
    stream: parser.StreamParser,
    /// The response as received, possibly with message markers (prompt.md, section 7).
    raw: std.ArrayList(u8) = .empty,
    result: parser.ParseResult = .{},
    /// The current response is still streaming.
    streaming: bool = true,
    store: Store,

    queries: std.StringArrayHashMapUnmanaged(QueryEntry) = .empty,
    cache: std.StringHashMapUnmanaged(CacheEntry) = .empty,
    mutations: std.StringArrayHashMapUnmanaged(MutationEntry) = .empty,
    pending: std.AutoHashMapUnmanaged(u64, PendingEntry) = .empty,
    next_request: u64 = 1,

    /// Owns the statement ids used as query and mutation keys.
    keys: std.heap.ArenaAllocator,
    parse_version: u64 = 0,
    data_version: u64 = 0,
    tree_arena: std.heap.ArenaAllocator,
    tree_key: ?[3]u64 = null,
    tree_cache: ?*Element = null,
    runtime_errors: std.ArrayList(errors.Error) = .empty,
    /// The JSON of the error list last reported to the host.
    reported_errors: std.ArrayList(u8) = .empty,

    const PendingEntry = struct { mem: Owned, what: Pending };

    pub fn init(gpa: Allocator, lib: *const Library, options: Options) Runtime {
        return .{
            .gpa = gpa,
            .lib = lib,
            .options = options,
            .stream = .init(gpa, lib),
            .store = .init(gpa),
            .keys = .init(gpa),
            .tree_arena = .init(gpa),
        };
    }

    pub fn deinit(rt: *Runtime) void {
        for (rt.queries.values()) |*q| q.deinit();
        rt.queries.deinit(rt.gpa);
        var cit = rt.cache.valueIterator();
        while (cit.next()) |c| {
            c.mem.arena.deinit();
            rt.gpa.free(c.key);
        }
        rt.cache.deinit(rt.gpa);
        for (rt.mutations.values()) |*m| m.deinit();
        rt.mutations.deinit(rt.gpa);
        var pit = rt.pending.valueIterator();
        while (pit.next()) |p| {
            if (p.what == .mutation) if (p.what.mutation.plan) |plan| plan.mem.arena.deinit();
            p.mem.arena.deinit();
        }
        rt.pending.deinit(rt.gpa);
        rt.stream.deinit();
        rt.raw.deinit(rt.gpa);
        rt.reported_errors.deinit(rt.gpa);
        rt.store.deinit();
        rt.keys.deinit();
        rt.tree_arena.deinit();
        rt.* = undefined;
    }

    // ─── Streaming ──────────────────────────────────────────────────────────

    /// Sets the response so far: OpenUI Lang, prose with fenced programs, or a stored
    /// message with marker lines. Pass `streaming = false` once it is complete (an `end`
    /// marker also completes it). Text that extends the previous text is parsed
    /// incrementally; replaced text is parsed afresh, keeping state and query results.
    pub fn update(rt: *Runtime, text: []const u8, streaming: bool) Allocator.Error!void {
        if (text.ptr != rt.raw.items.ptr) {
            rt.raw.clearRetainingCapacity();
            try rt.raw.appendSlice(rt.gpa, text);
        }
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const msg = try message.parse(scratch.allocator(), rt.raw.items, streaming);
        const still = streaming and !msg.end;
        try rt.afterParse(try rt.stream.set(msg.content, !still), still);
    }

    /// Appends a chunk of the streaming response.
    pub fn push(rt: *Runtime, chunk: []const u8) Allocator.Error!void {
        if (!rt.streaming) rt.raw.clearRetainingCapacity(); // a finished response: a new stream
        try rt.raw.appendSlice(rt.gpa, chunk);
        try rt.update(rt.raw.items, true);
    }

    /// Ends the stream: the pending tail is finalized and interactive features start.
    pub fn finish(rt: *Runtime) Allocator.Error!void {
        try rt.update(rt.raw.items, false);
    }

    fn afterParse(rt: *Runtime, result: parser.ParseResult, streaming: bool) Allocator.Error!void {
        rt.result = result;
        rt.streaming = streaming;
        rt.parse_version += 1;
        // State declarations initialize as they arrive; a default from a truncated
        // statement is replaced when the full one arrives, unless the user changed it.
        try rt.store.applyDefaults(rt.result.state);
        if (!streaming) {
            try rt.registerMutations();
            try rt.syncQueries();
        }
    }

    /// Restores persisted state (`$name` keys and form fields) over the defaults.
    pub fn restoreState(rt: *Runtime, state: []const Field) Allocator.Error!void {
        try rt.store.restore(state);
        try rt.stateChanged();
    }

    // ─── Evaluation ─────────────────────────────────────────────────────────

    fn getState(ptr: ?*anyopaque, name: []const u8) Value {
        const rt: *Runtime = @ptrCast(@alignCast(ptr.?));
        const v = rt.store.get(name) orelse return .null;
        return unwrapField(v);
    }

    fn resolveRef(ptr: ?*anyopaque, name: []const u8) Value {
        const rt: *Runtime = @ptrCast(@alignCast(ptr.?));
        if (rt.mutations.getPtr(name)) |m| return mutationValue(rt.tree_arena.allocator(), m) catch .null;
        return rt.queryResult(name);
    }

    fn context(rt: *Runtime, arena: Allocator) eval.Context {
        return .{ .arena = arena, .lib = rt.lib, .scope = .{ .ptr = @ptrCast(rt), .get_state = getState, .resolve_ref = resolveRef } };
    }

    /// The evaluated page to draw, or null when nothing renders yet. Valid until the next
    /// call that changes the runtime.
    pub fn tree(rt: *Runtime) Allocator.Error!?*Element {
        const key = [3]u64{ rt.parse_version, rt.store.version, rt.data_version };
        if (rt.tree_key) |k| if (std.mem.eql(u64, &k, &key)) return rt.tree_cache;
        // The parse result lives in the parser; the tree arena holds only evaluations.
        _ = rt.tree_arena.reset(.retain_capacity);
        const a = rt.tree_arena.allocator();
        rt.runtime_errors = .empty;
        const ctx = rt.context(a);
        rt.tree_cache = try eval.evaluateRoot(&ctx, rt.result.root, rt.result.root_expression, &rt.runtime_errors);
        rt.tree_key = key;
        return rt.tree_cache;
    }

    /// Evaluates an expression against the current state, in `arena`.
    pub fn evaluate(rt: *Runtime, arena: Allocator, node: *const Node) Allocator.Error!Value {
        const ctx = rt.context(arena);
        return eval.evaluate(&ctx, node);
    }

    /// The error list a host reports (section 8.3). Parser errors are held back while
    /// streaming. Allocated in `arena`.
    pub fn errorList(rt: *Runtime, arena: Allocator) Allocator.Error![]const errors.Error {
        var out: std.ArrayList(errors.Error) = .empty;
        if (!rt.streaming) {
            try out.appendSlice(arena, rt.result.errors);
            _ = try rt.tree();
            try out.appendSlice(arena, rt.runtime_errors.items);
            for (rt.queries.values()) |q| if (q.err) |e| try out.append(arena, e);
            for (rt.mutations.values()) |m| if (m.err) |e| try out.append(arena, e);
        }
        return out.items;
    }

    /// The error list to report, when it changed since the last report (section 8.3):
    /// errors clear when a stream starts, an unchanged list is never reported again, and
    /// recovery reports an empty list. Returns null when there is nothing new. Allocated
    /// in `arena`.
    pub fn pollErrors(rt: *Runtime, arena: Allocator) Allocator.Error!?[]const errors.Error {
        const list = try rt.errorList(arena);
        var aw: std.Io.Writer.Allocating = .init(arena);
        errors.writeJsonList(list, &aw.writer) catch return error.OutOfMemory;
        if (std.mem.eql(u8, aw.written(), rt.reported_errors.items)) return null;
        // Nothing was reported yet and there are no errors: an empty first list is no news.
        if (rt.reported_errors.items.len == 0 and list.len == 0) {
            try rt.reported_errors.appendSlice(rt.gpa, "[]");
            return null;
        }
        rt.reported_errors.clearRetainingCapacity();
        try rt.reported_errors.appendSlice(rt.gpa, aw.written());
        return list;
    }

    // ─── Fields and bindings ────────────────────────────────────────────────

    /// A field's value: in a form, or page-level.
    pub fn getField(rt: *Runtime, form: ?[]const u8, name: []const u8) ?Value {
        if (form) |f| {
            const data = rt.store.get(f) orelse return null;
            const v = data.get(name) orelse return null;
            return unwrapField(v);
        }
        const v = rt.store.get(name) orelse return null;
        return unwrapField(v);
    }

    /// Writes a field as `{ value, componentType }`, under its form or page-level.
    pub fn setField(rt: *Runtime, form: ?[]const u8, component_type: ?[]const u8, name: []const u8, v: Value) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const wrapped: Value = .{ .object = try a.dupe(Field, &.{
            .{ .key = "value", .value = v },
            .{ .key = "componentType", .value = if (component_type) |t| .{ .string = t } else .null },
        }) };
        if (form) |f| {
            var fields: std.ArrayList(Field) = .empty;
            if (rt.store.get(f)) |existing| if (existing == .object) try fields.appendSlice(a, existing.object);
            for (fields.items) |*x| {
                if (std.mem.eql(u8, x.key, name)) {
                    x.value = wrapped;
                    break;
                }
            } else try fields.append(a, .{ .key = name, .value = wrapped });
            try rt.store.set(f, .{ .object = fields.items }, false);
        } else {
            try rt.store.set(name, wrapped, false);
        }
        try rt.stateChanged();
    }

    /// Writes through a two-way binding: the binding's expression with `$value = v`.
    pub fn setBinding(rt: *Runtime, binding: value_mod.Binding, v: Value) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        var ctx = rt.context(scratch.allocator());
        ctx.value_override = v;
        const next = try eval.evaluate(&ctx, binding.expr);
        try rt.store.set(binding.target, next, false);
        try rt.stateChanged();
    }

    /// Reads a binding's current value.
    pub fn bindingValue(rt: *Runtime, binding: value_mod.Binding) Value {
        return getState(@ptrCast(rt), binding.target);
    }

    fn stateChanged(rt: *Runtime) Allocator.Error!void {
        // Queries read `$variables`: a change runs the ones whose arguments changed.
        if (!rt.streaming) try rt.syncQueries();
    }

    /// The form state an event carries: the named form, or the whole store.
    fn formPayload(rt: *Runtime, arena: Allocator, form: ?[]const u8) Allocator.Error!Value {
        if (form) |f| if (rt.store.get(f)) |data| if (data == .object) {
            return .{ .object = try arena.dupe(Field, &.{.{ .key = f, .value = data }}) };
        };
        return rt.store.snapshot(arena);
    }

    // ─── Actions ────────────────────────────────────────────────────────────

    /// Runs a component's action. `action` is the action prop: a plan, a legacy
    /// `{ type, params }` object, or null (a button without an action sends its label).
    pub fn triggerAction(rt: *Runtime, label: []const u8, form: ?[]const u8, action: Value) Allocator.Error!void {
        switch (action) {
            .plan => |p| {
                const run = try rt.gpa.create(PlanRun);
                run.* = .{ .mem = .init(rt.gpa), .steps = &.{}, .form_name = null };
                const a = run.mem.a();
                run.form_name = if (form) |f| try a.dupe(u8, f) else null;
                const steps = try a.alloc(Step, p.steps.len);
                for (p.steps, steps) |s, *o| o.* = try cloneStep(a, s);
                run.steps = steps;
                try rt.continuePlan(run);
            },
            .object => {
                var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
                defer scratch.deinit();
                const a = scratch.allocator();
                const t = action.get("type") orelse Value.null;
                const kind = if (t == .string and t.string.len > 0) t.string else "continue_conversation";
                // Only a real call delivers a custom action; data cannot pose as one.
                if (rt.lib.actions.contains(kind)) return;
                var params: std.ArrayList(Field) = .empty;
                if (action.get("params")) |p| if (p == .object) try params.appendSlice(a, p.object);
                if (action.get("url")) |u| if (u.truthy()) try params.append(a, .{ .key = "url", .value = u });
                if (action.get("context")) |c| if (c.truthy()) try params.append(a, .{ .key = "context", .value = c });
                try rt.emit(a, .{
                    .type = kind,
                    .params = .{ .object = params.items },
                    .human_friendly_message = label,
                    .form_state = try rt.formPayload(a, form),
                    .form_name = form,
                });
            },
            else => {
                var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
                defer scratch.deinit();
                const a = scratch.allocator();
                try rt.emit(a, .{
                    .type = "continue_conversation",
                    .params = .{ .object = &.{} },
                    .human_friendly_message = label,
                    .form_state = try rt.formPayload(a, form),
                    .form_name = form,
                });
            },
        }
    }

    fn emit(rt: *Runtime, _: Allocator, event: ActionEvent) Allocator.Error!void {
        const h = rt.options.on_action orelse return;
        h.call(h.ptr, &event);
    }

    fn finishPlan(rt: *Runtime, run: *PlanRun) void {
        run.mem.arena.deinit();
        rt.gpa.destroy(run);
    }

    /// Runs steps in order. A mutation is awaited: when the tool answers later, the plan
    /// resumes from `completeTool`. A failed mutation stops the rest.
    fn continuePlan(rt: *Runtime, run: *PlanRun) Allocator.Error!void {
        while (run.next < run.steps.len) {
            const step = run.steps[run.next];
            run.next += 1;
            var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            switch (step) {
                .run => |r| switch (r.kind) {
                    .query => try rt.invalidate(r.statement_id),
                    .mutation => {
                        const outcome = try rt.fireMutation(r.statement_id, run);
                        switch (outcome) {
                            .waiting => return, // resumed by completeTool
                            .failed => return rt.finishPlan(run),
                            .done => {},
                        }
                    },
                },
                .to_assistant => |t| {
                    var params: std.ArrayList(Field) = .empty;
                    if (t.context) |c| try params.append(a, .{ .key = "context", .value = c });
                    try rt.emit(a, .{
                        .type = "continue_conversation",
                        .params = .{ .object = params.items },
                        .human_friendly_message = t.message,
                        .form_state = try rt.formPayload(a, run.form_name),
                        .form_name = run.form_name,
                    });
                },
                .open_url => |o| try rt.emit(a, .{
                    .type = "open_url",
                    .params = .{ .object = try a.dupe(Field, &.{.{ .key = "url", .value = .{ .string = o.url } }}) },
                    .human_friendly_message = "",
                    .form_state = try rt.formPayload(a, run.form_name),
                    .form_name = run.form_name,
                }),
                .custom => |c| try rt.emit(a, .{
                    .type = c.name,
                    .params = .{ .object = c.params },
                    .human_friendly_message = "",
                    .form_state = try rt.formPayload(a, run.form_name),
                    .form_name = run.form_name,
                }),
                .set => |s| {
                    const v = try rt.evaluate(a, s.value);
                    try rt.store.set(s.target, v, false);
                    try rt.stateChanged();
                },
                .reset => |r| {
                    for (r.targets) |target| try rt.store.set(target, rt.result.stateDefault(target) orelse .null, true);
                    try rt.stateChanged();
                },
            }
        }
        rt.finishPlan(run);
    }

    // ─── Tools ──────────────────────────────────────────────────────────────

    fn startRequest(rt: *Runtime, what: Pending, tool: []const u8, args: Value) Allocator.Error!?u64 {
        const provider = rt.options.tools orelse return null;
        const id = rt.next_request;
        rt.next_request += 1;
        var mem: Owned = .init(rt.gpa);
        const a = mem.a();
        const owned: Pending = switch (what) {
            .query => |q| .{ .query = .{ .statement = try a.dupe(u8, q.statement), .key = try a.dupe(u8, q.key) } },
            .mutation => |m| .{ .mutation = .{ .statement = try a.dupe(u8, m.statement), .plan = m.plan } },
        };
        try rt.pending.put(rt.gpa, id, .{ .mem = mem, .what = owned });
        provider.call(provider.ptr, rt, .{ .id = id, .tool = tool, .args = args });
        return id;
    }

    /// Answers a tool request. Unknown or already answered ids are ignored.
    pub fn completeTool(rt: *Runtime, id: u64, outcome: ToolResult) Allocator.Error!void {
        var entry = (rt.pending.fetchRemove(id) orelse return).value;
        defer entry.mem.arena.deinit();
        switch (entry.what) {
            .query => |q| try rt.queryAnswered(q.statement, q.key, outcome),
            .mutation => |m| {
                const ok = try rt.mutationAnswered(m.statement, outcome);
                if (m.plan) |plan| {
                    if (ok) try rt.continuePlan(plan) else rt.finishPlan(plan);
                }
            },
        }
    }

    fn toolError(a: Allocator, source: errors.Source, statement: []const u8, tool: []const u8, outcome: ToolResult) Allocator.Error!errors.Error {
        const noun = if (source == .query) "Query" else "Mutation";
        return switch (outcome) {
            .not_found => |available| .{
                .source = source,
                .code = .tool_not_found,
                .statement_id = statement,
                .component = noun,
                .tool_name = tool,
                .message = try std.fmt.allocPrint(a, "{s} tool \"{s}\" not found", .{ noun, tool }),
                .hint = if (available.len > 0) try std.fmt.allocPrint(a, "Available tools: {s}", .{try std.mem.join(a, ", ", available)}) else null,
            },
            .mcp_error => |msg| .{
                .source = source,
                .code = .mcp_error,
                .statement_id = statement,
                .component = noun,
                .tool_name = tool,
                .message = try std.fmt.allocPrint(a, "{s} \"{s}\" returned an error: {s}", .{ noun, tool, msg }),
            },
            .failed => |msg| .{
                .source = source,
                .code = .tool_error,
                .statement_id = statement,
                .component = noun,
                .tool_name = tool,
                .message = try std.fmt.allocPrint(a, "{s} \"{s}\" failed: {s}", .{ noun, tool, msg }),
            },
            .ok => unreachable,
        };
    }

    // ─── Queries (section 6.1) ──────────────────────────────────────────────

    fn getData(rt: *const Runtime, id: []const u8) ?Value {
        const q = rt.queries.getPtr(id) orelse return null;
        if (rt.cache.getPtr(q.cache_key)) |c| if (c.data) |d| return d;
        if (q.prev_key) |pk| if (rt.cache.getPtr(pk)) |c| return c.data;
        return null;
    }

    /// The latest result, or the defaults before the first one.
    pub fn queryResult(rt: *const Runtime, id: []const u8) Value {
        const q = rt.queries.getPtr(id) orelse return .null;
        return rt.getData(id) orelse q.defaults;
    }

    /// True while a query (or a query it waits on) is fetching.
    pub fn isLoading(rt: *const Runtime, id: []const u8) bool {
        const q = rt.queries.getPtr(id) orelse return false;
        return q.loading;
    }

    /// Re-evaluates every query statement against the current state; fetches the ones
    /// whose tool, arguments, or state dependencies changed.
    pub fn syncQueries(rt: *Runtime) Allocator.Error!void {
        if (rt.streaming) return;
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ctx = rt.context(a);

        // Queries no longer in the program are dropped.
        var i: usize = rt.queries.count();
        while (i > 0) {
            i -= 1;
            const id = rt.queries.keys()[i];
            if (rt.result.query(id) == null) {
                var q = rt.queries.values()[i];
                rt.queries.orderedRemoveAt(i);
                rt.dropCacheIfUnused(q.cache_key);
                q.deinit();
            }
        }

        for (rt.result.queries) |stmt| {
            const tool_v = if (stmt.tool) |t| try eval.evaluate(&ctx, t) else Value.null;
            const tool = if (tool_v == .null) "" else try tool_v.toString(a);
            const args = if (stmt.args) |n| try eval.evaluate(&ctx, n) else Value.null;
            const defaults = if (stmt.defaults) |n| try eval.evaluate(&ctx, n) else Value.null;
            const refresh = if (stmt.refresh) |n| (try eval.evaluate(&ctx, n)).toNumber() else 0;
            var deps: std.ArrayList(Field) = .empty;
            for (stmt.deps) |d| try deps.append(a, .{ .key = d, .value = getState(@ptrCast(rt), d) });
            const key = try cacheKey(a, tool, args, if (deps.items.len > 0) Value{ .object = deps.items } else null);

            var entry: QueryEntry = .{ .mem = .init(rt.gpa), .tool = "", .args = .null, .defaults = .null, .cache_key = "" };
            const ea = entry.mem.a();
            entry.tool = try ea.dupe(u8, tool);
            entry.args = try args.clone(ea);
            entry.defaults = try defaults.clone(ea);
            entry.cache_key = try ea.dupe(u8, key);
            const gop = try rt.queries.getOrPut(rt.gpa, stmt.id);
            if (gop.found_existing) {
                var old = gop.value_ptr.*;
                entry.loading = old.loading;
                entry.ever_fetched = old.ever_fetched;
                entry.needs_refetch = old.needs_refetch;
                entry.next_due_ns = old.next_due_ns;
                entry.refresh_ms = old.refresh_ms;
                if (old.err) |e| entry.err = try cloneError(ea, e);
                const changed = !std.mem.eql(u8, old.cache_key, key);
                const prev: ?[]const u8 = if (changed) old.cache_key else old.prev_key;
                if (prev) |p| entry.prev_key = try ea.dupe(u8, p);
                old.deinit();
            } else {
                gop.key_ptr.* = try rt.ownKey(stmt.id);
            }
            gop.value_ptr.* = entry;
            const q = gop.value_ptr;

            // A query waits until the queries it reads have a result.
            q.waiting = false;
            for (stmt.wait_for) |dep| if (rt.getData(dep) == null) {
                q.waiting = true;
            };
            if (q.waiting) continue;

            const cached = rt.cache.getPtr(key);
            const settled = if (cached) |c| c.data != null or c.failed else false;
            const in_flight = if (cached) |c| c.in_flight else false;
            if (!settled and !in_flight) try rt.fetch(stmt.id, key);

            const ms: u64 = if (refresh > 0) @intFromFloat(refresh * 1000) else 0;
            if (rt.queries.getPtr(stmt.id)) |qq| qq.refresh_ms = ms;
        }
        rt.data_version += 1;
    }

    /// Statement ids are borrowed from the parse; the maps keep their own copies.
    fn ownKey(rt: *Runtime, id: []const u8) Allocator.Error![]const u8 {
        return rt.keys.allocator().dupe(u8, id);
    }

    fn dropCacheIfUnused(rt: *Runtime, key: []const u8) void {
        for (rt.queries.values()) |q| {
            if (std.mem.eql(u8, q.cache_key, key)) return;
            if (q.prev_key) |p| if (std.mem.eql(u8, p, key)) return;
        }
        if (rt.cache.fetchRemove(key)) |kv| {
            var c = kv.value;
            c.mem.arena.deinit();
            rt.gpa.free(c.key);
        }
    }

    fn fetch(rt: *Runtime, id: []const u8, key: []const u8) Allocator.Error!void {
        if (rt.options.tools == null) return;
        const q = rt.queries.getPtr(id) orelse return;
        if (!rt.cache.contains(key)) {
            const owned = try rt.gpa.dupe(u8, key);
            errdefer rt.gpa.free(owned);
            try rt.cache.put(rt.gpa, owned, .{ .key = owned, .mem = .init(rt.gpa) });
        }
        const gop = rt.cache.getEntry(key).?;
        gop.value_ptr.in_flight = true;
        q.loading = true;
        rt.data_version += 1;
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const args = if (q.args == .null) Value{ .object = &.{} } else try q.args.clone(scratch.allocator());
        const tool = try scratch.allocator().dupe(u8, q.tool);
        _ = try rt.startRequest(.{ .query = .{ .statement = id, .key = key } }, tool, args);
    }

    fn queryAnswered(rt: *Runtime, id: []const u8, key: []const u8, outcome: ToolResult) Allocator.Error!void {
        const cache = rt.cache.getPtr(key);
        if (cache) |c| c.in_flight = false;
        const q = rt.queries.getPtr(id) orelse return;
        // A result for stale arguments is discarded.
        if (!std.mem.eql(u8, q.cache_key, key)) {
            rt.data_version += 1;
            return;
        }
        const c = cache orelse return;
        switch (outcome) {
            .ok => |data| {
                _ = c.mem.arena.reset(.retain_capacity);
                c.data = try data.clone(c.mem.a());
                c.failed = false;
                for (rt.queries.values()) |*other| if (std.mem.eql(u8, other.cache_key, key)) {
                    other.err = null;
                };
                q.ever_fetched = true;
                if (q.prev_key) |p| {
                    q.prev_key = null;
                    rt.dropCacheIfUnused(p);
                }
            },
            else => {
                for (rt.queries.keys(), rt.queries.values()) |sid, *other| {
                    if (!std.mem.eql(u8, other.cache_key, key)) continue;
                    other.err = try toolError(other.mem.a(), .query, sid, other.tool, outcome);
                }
                c.failed = true;
            },
        }
        q.loading = false;
        rt.data_version += 1;
        if (q.needs_refetch) {
            q.needs_refetch = false;
            try rt.fetch(id, q.cache_key);
        }
        // Queries that read this result run again with it.
        try rt.syncQueries();
    }

    /// Fetches a query again (`@Run` on a query, or a host retry).
    pub fn invalidate(rt: *Runtime, id: []const u8) Allocator.Error!void {
        const q = rt.queries.getPtr(id) orelse return;
        if (q.waiting) return;
        if (rt.cache.getPtr(q.cache_key)) |c| if (c.in_flight) {
            q.needs_refetch = true;
            return;
        };
        try rt.fetch(id, q.cache_key);
    }

    /// Runs queries whose refresh interval elapsed. Call it from the host's loop with a
    /// monotonic clock in nanoseconds.
    pub fn tick(rt: *Runtime, now_ns: i128) Allocator.Error!void {
        if (rt.streaming) return;
        var due: std.ArrayList([]const u8) = .empty;
        defer due.deinit(rt.gpa);
        for (rt.queries.keys(), rt.queries.values()) |id, *q| {
            if (q.refresh_ms == 0 or q.waiting) continue;
            const next = q.next_due_ns orelse {
                q.next_due_ns = now_ns + @as(i128, q.refresh_ms) * std.time.ns_per_ms;
                continue;
            };
            if (now_ns < next) continue;
            q.next_due_ns = now_ns + @as(i128, q.refresh_ms) * std.time.ns_per_ms;
            try due.append(rt.gpa, id);
        }
        for (due.items) |id| try rt.invalidate(id);
    }

    // ─── Mutations (section 6.2) ────────────────────────────────────────────

    fn registerMutations(rt: *Runtime) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const ctx = rt.context(scratch.allocator());
        var i: usize = rt.mutations.count();
        while (i > 0) {
            i -= 1;
            if (rt.result.mutation(rt.mutations.keys()[i]) == null) {
                var m = rt.mutations.values()[i];
                rt.mutations.orderedRemoveAt(i);
                m.deinit();
            }
        }
        for (rt.result.mutations) |stmt| {
            const tool_v = if (stmt.tool) |t| try eval.evaluate(&ctx, t) else Value.null;
            const tool = if (tool_v == .null) "" else try tool_v.toString(scratch.allocator());
            if (rt.mutations.getPtr(stmt.id)) |m| {
                if (std.mem.eql(u8, m.tool, tool)) continue;
                // A new tool starts the mutation over.
                const fresh = try MutationEntry.init(rt.gpa, tool);
                m.deinit();
                m.* = fresh;
                continue;
            }
            var entry = try MutationEntry.init(rt.gpa, tool);
            errdefer entry.deinit();
            try rt.mutations.put(rt.gpa, try rt.ownKey(stmt.id), entry);
        }
        rt.data_version += 1;
    }

    const FireOutcome = enum { done, waiting, failed };

    fn fireMutation(rt: *Runtime, id: []const u8, plan: *PlanRun) Allocator.Error!FireOutcome {
        if (rt.options.tools == null) return .failed;
        const m = rt.mutations.getPtr(id) orelse return .failed;
        // While loading, a second run is rejected.
        if (m.status == .loading) return .failed;
        const stmt = rt.result.mutation(id) orelse return .failed;
        var scratch: std.heap.ArenaAllocator = .init(rt.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = if (stmt.args) |n| try rt.evaluate(a, n) else Value{ .object = &.{} };
        m.status = .loading;
        rt.data_version += 1;
        const tool = try a.dupe(u8, m.tool);
        const req = (try rt.startRequest(.{ .mutation = .{ .statement = id } }, tool, args)) orelse return .failed;
        // Answered during the call: read the outcome now.
        if (rt.pending.getPtr(req)) |p| {
            p.what.mutation.plan = plan;
            return .waiting;
        }
        const after = rt.mutations.getPtr(id) orelse return .failed;
        return if (after.status == .success) .done else .failed;
    }

    fn mutationAnswered(rt: *Runtime, id: []const u8, outcome: ToolResult) Allocator.Error!bool {
        const m = rt.mutations.getPtr(id) orelse return false;
        _ = m.result_mem.arena.reset(.retain_capacity);
        const a = m.result_mem.a();
        rt.data_version += 1;
        switch (outcome) {
            .ok => |data| {
                m.status = .success;
                m.data = try data.clone(a);
                m.err_message = .null;
                m.err = null;
                return true;
            },
            .not_found, .failed, .mcp_error => {
                m.status = .@"error";
                m.data = .null;
                m.err_message = .{ .string = switch (outcome) {
                    .failed, .mcp_error => |msg| try a.dupe(u8, msg),
                    else => try std.fmt.allocPrint(a, "Tool \"{s}\" not found", .{m.tool}),
                } };
                m.err = try toolError(a, .mutation, id, m.tool, outcome);
                return false;
            },
        }
    }

    pub fn mutationStatus(rt: *const Runtime, id: []const u8) ?MutationStatus {
        const m = rt.mutations.getPtr(id) orelse return null;
        return m.status;
    }
};

/// `{ status, data, error }`.
fn mutationValue(a: Allocator, m: *const MutationEntry) Allocator.Error!Value {
    return .{ .object = try a.dupe(Field, &.{
        .{ .key = "status", .value = .{ .string = @tagName(m.status) } },
        .{ .key = "data", .value = m.data },
        .{ .key = "error", .value = m.err_message },
    }) };
}

/// A form field is stored as `{ value, componentType }`; expressions read the value.
pub fn unwrapField(v: Value) Value {
    if (v == .object) if (v.get("value")) |inner| return inner;
    return v;
}

fn cloneError(a: Allocator, e: errors.Error) Allocator.Error!errors.Error {
    var out = e;
    out.message = try a.dupe(u8, e.message);
    if (e.statement_id) |s| out.statement_id = try a.dupe(u8, s);
    if (e.component) |s| out.component = try a.dupe(u8, s);
    if (e.tool_name) |s| out.tool_name = try a.dupe(u8, s);
    if (e.hint) |s| out.hint = try a.dupe(u8, s);
    if (e.path) |s| out.path = try a.dupe(u8, s);
    return out;
}

fn cloneStep(a: Allocator, s: Step) Allocator.Error!Step {
    return switch (s) {
        .run => |r| .{ .run = .{ .statement_id = try a.dupe(u8, r.statement_id), .kind = r.kind } },
        .to_assistant => |t| .{ .to_assistant = .{
            .message = try a.dupe(u8, t.message),
            .context = if (t.context) |c| try c.clone(a) else null,
        } },
        .open_url => |o| .{ .open_url = .{ .url = try a.dupe(u8, o.url) } },
        .set => |st| .{ .set = .{ .target = try a.dupe(u8, st.target), .value = try st.value.clone(a) } },
        .reset => |r| blk: {
            const targets = try a.alloc([]const u8, r.targets.len);
            for (r.targets, targets) |t, *o| o.* = try a.dupe(u8, t);
            break :blk .{ .reset = .{ .targets = targets } };
        },
        .custom => |c| blk: {
            const params = try a.alloc(Field, c.params.len);
            for (c.params, params) |f, *o| o.* = .{ .key = try a.dupe(u8, f.key), .value = try f.value.clone(a) };
            break :blk .{ .custom = .{ .name = try a.dupe(u8, c.name), .params = params } };
        },
    };
}

/// JSON with object keys sorted, so equal arguments give equal keys.
fn writeStable(w: *std.Io.Writer, v: Value) std.Io.Writer.Error!void {
    switch (v) {
        .object => |fields| {
            var order: [64]usize = undefined;
            const n = @min(fields.len, order.len);
            for (order[0..n], 0..) |*o, i| o.* = i;
            std.sort.insertion(usize, order[0..n], fields, struct {
                fn lt(f: []const Field, x: usize, y: usize) bool {
                    return std.mem.order(u8, f[x].key, f[y].key) == .lt;
                }
            }.lt);
            try w.writeByte('{');
            for (order[0..n], 0..) |idx, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(fields[idx].key, .{}, w);
                try w.writeByte(':');
                try writeStable(w, fields[idx].value);
            }
            try w.writeByte('}');
        },
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeStable(w, item);
            }
            try w.writeByte(']');
        },
        else => try v.writeJson(w),
    }
}

fn cacheKey(a: Allocator, tool: []const u8, args: Value, deps: ?Value) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    w.writeAll(tool) catch return error.OutOfMemory;
    w.writeAll("::") catch return error.OutOfMemory;
    writeStable(w, args) catch return error.OutOfMemory;
    if (deps) |d| {
        w.writeAll("::") catch return error.OutOfMemory;
        writeStable(w, d) catch return error.OutOfMemory;
    }
    return aw.written();
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

const test_spec =
    \\{"root":"Stack","schema":{
    \\ "properties":{"Stack":{"$ref":"#/$defs/Stack"},"Button":{"$ref":"#/$defs/Button"},"Input":{"$ref":"#/$defs/Input"},"Metric":{"$ref":"#/$defs/Metric"}},
    \\ "$defs":{
    \\  "Stack":{"type":"object","properties":{"children":{"type":"array"}},"required":["children"]},
    \\  "Button":{"type":"object","properties":{"label":{"type":"string"},"action":{"$ref":"#/$defs/ActionExpression"}},"required":["label"]},
    \\  "Input":{"type":"object","properties":{"name":{"type":"string"},"value":{"type":"string"}},"required":["name"]},
    \\  "Metric":{"type":"object","properties":{"label":{"type":"string"},"value":{"type":"number"}},"required":["label","value"]},
    \\  "ActionExpression":{"anyOf":[{"type":"object","properties":{"type":{"type":"string"}},"required":["type"]}]}}},
    \\"components":{"Input":{"signature":"Input(name: string, value?: $binding<string>)"}}}
;

/// A tool host that answers later, as a network host would.
const LaterTools = struct {
    gpa: Allocator,
    waiting: std.ArrayList(u64) = .empty,
    calls: usize = 0,
    events: usize = 0,

    fn call(ptr: ?*anyopaque, _: *Runtime, req: ToolRequest) void {
        const self: *LaterTools = @ptrCast(@alignCast(ptr.?));
        self.calls += 1;
        self.waiting.append(self.gpa, req.id) catch {};
    }

    fn onAction(ptr: ?*anyopaque, _: *const ActionEvent) void {
        const self: *LaterTools = @ptrCast(@alignCast(ptr.?));
        self.events += 1;
    }
};

test "a plan waits for an asynchronous mutation, then resumes" {
    var lib = try Library.fromSpecJson(testing.allocator, test_spec);
    defer lib.deinit();
    var host: LaterTools = .{ .gpa = testing.allocator };
    defer host.waiting.deinit(testing.allocator);
    var rt: Runtime = .init(testing.allocator, &lib, .{
        .tools = .{ .ptr = @ptrCast(&host), .call = LaterTools.call },
        .on_action = .{ .ptr = @ptrCast(&host), .call = LaterTools.onAction },
    });
    defer rt.deinit();

    try rt.update(
        \\$title = "Bug"
        \\root = Stack([save, Metric("Rows", @Count(rows.items))])
        \\rows = Query("list", {q: $title}, {items: []})
        \\create = Mutation("create", {title: $title})
        \\save = Button("Save", Action([@Run(create), @Set($title, "Done"), @ToAssistant("Saved")]))
    , false);
    try testing.expectEqual(@as(usize, 1), host.calls); // the query
    const save = (try rt.tree()).?.prop("children").?.array[0].element;
    try rt.triggerAction("Save", null, save.prop("action").?);
    try testing.expectEqual(MutationStatus.loading, rt.mutationStatus("create").?);
    try testing.expectEqual(@as(usize, 0), host.events); // waiting on the mutation

    // The program streams on while the mutation is in flight.
    try rt.update(
        \\$title = "Bug"
        \\root = Stack([save, Metric("Rows", @Count(rows.items))])
        \\rows = Query("list", {q: $title}, {items: []})
        \\create = Mutation("create", {title: $title})
        \\save = Button("Save", Action([@Run(create), @Set($title, "Done"), @ToAssistant("Saved")]))
        \\extra = Metric("x", 1)
    , false);

    const fields = [_]Field{.{ .key = "id", .value = .{ .number = 7 } }};
    try rt.completeTool(host.waiting.items[1], .{ .ok = .{ .object = &fields } });
    try testing.expectEqual(MutationStatus.success, rt.mutationStatus("create").?);
    try testing.expectEqualStrings("Done", rt.store.get("$title").?.string);
    try testing.expectEqual(@as(usize, 1), host.events);
    // $title changed, so the query runs again with new arguments.
    try testing.expectEqual(@as(usize, 3), host.calls);

    // A result for stale arguments is discarded; the current one is shown.
    const items = [_]Value{ .{ .number = 1 }, .{ .number = 2 } };
    const data = [_]Field{.{ .key = "items", .value = .{ .array = &items } }};
    try rt.completeTool(host.waiting.items[0], .{ .ok = .{ .object = &data } });
    try testing.expectEqual(@as(f64, 0), (try rt.tree()).?.prop("children").?.array[1].element.prop("value").?.number);
    try rt.completeTool(host.waiting.items[2], .{ .ok = .{ .object = &data } });
    try testing.expectEqual(@as(f64, 2), (try rt.tree()).?.prop("children").?.array[1].element.prop("value").?.number);
}

test "a failed mutation stops the plan and reports tool-not-found" {
    var lib = try Library.fromSpecJson(testing.allocator, test_spec);
    defer lib.deinit();
    var host: LaterTools = .{ .gpa = testing.allocator };
    defer host.waiting.deinit(testing.allocator);
    var rt: Runtime = .init(testing.allocator, &lib, .{
        .tools = .{ .ptr = @ptrCast(&host), .call = LaterTools.call },
        .on_action = .{ .ptr = @ptrCast(&host), .call = LaterTools.onAction },
    });
    defer rt.deinit();
    try rt.update("root = Stack([b])\nm = Mutation(\"nope\", {})\nb = Button(\"Go\", Action([@Run(m), @ToAssistant(\"x\")]))", false);
    try rt.triggerAction("Go", null, (try rt.tree()).?.prop("children").?.array[0].element.prop("action").?);
    try rt.completeTool(host.waiting.items[0], .{ .not_found = &.{"list"} });
    try testing.expectEqual(@as(usize, 0), host.events);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try rt.errorList(arena.allocator());
    try testing.expectEqual(errors.Code.tool_not_found, list[0].code);
    try testing.expectEqualStrings("Available tools: list", list[0].hint.?);
}

test "errors are reported once per change, and recovery reports an empty list" {
    var lib = try Library.fromSpecJson(testing.allocator, test_spec);
    defer lib.deinit();
    var rt: Runtime = .init(testing.allocator, &lib, .{});
    defer rt.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try rt.update("root = Stack([Nope()])", true);
    try testing.expect(try rt.pollErrors(a) == null); // held back while streaming
    try rt.finish();
    try testing.expectEqual(@as(usize, 1), (try rt.pollErrors(a)).?.len);
    try testing.expect(try rt.pollErrors(a) == null); // unchanged
    try rt.update("root = Stack([])", true); // a new stream clears them
    try testing.expectEqual(@as(usize, 0), (try rt.pollErrors(a)).?.len);
    try rt.finish();
    try testing.expect(try rt.pollErrors(a) == null);
}

test "streaming: defaults update until the user types, bindings write the store" {
    var lib = try Library.fromSpecJson(testing.allocator, test_spec);
    defer lib.deinit();
    var rt: Runtime = .init(testing.allocator, &lib, .{});
    defer rt.deinit();
    try rt.push("$q = \"hel");
    try testing.expectEqualStrings("hel", rt.store.get("$q").?.string);
    try rt.push("lo\"\nroot = Stack([Input(\"q\", $q)])\n");
    try testing.expectEqualStrings("hello", rt.store.get("$q").?.string);
    const input = (try rt.tree()).?.prop("children").?.array[0].element;
    try rt.setBinding(input.prop("value").?.binding, .{ .string = "typed" });
    try rt.push("$q = \"other\"\n");
    try rt.finish();
    try testing.expectEqualStrings("typed", rt.store.get("$q").?.string);
}
