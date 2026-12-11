//! Level 2 conformance: replays `interactions.json` against the headless runtime.
//!
//! The test renderers match the reference runner's: `Form` renders its children under
//! its name, `Input` registers a typing handler (a bound `$variable` takes the text,
//! otherwise a form field), `Button` registers a click that triggers its action, and any
//! other component renders all its props.

const std = @import("std");
const openui = @import("openui");
const Allocator = std.mem.Allocator;
const json = std.json;
const Value = openui.value.Value;
const Element = openui.value.Element;
const Runtime = openui.runtime.Runtime;

const Recorder = struct {
    a: Allocator,
    /// Tool name to the result it returns from now on.
    tools: std.StringArrayHashMapUnmanaged(Value) = .empty,
    calls: std.ArrayList([]const u8) = .empty,
    events: std.ArrayList([]const u8) = .empty,

    fn callTool(ptr: ?*anyopaque, rt: *Runtime, req: openui.runtime.ToolRequest) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr.?));
        const result = self.tools.get(req.tool) orelse {
            rt.completeTool(req.id, .{ .not_found = self.tools.keys() }) catch {};
            return;
        };
        const args = req.args.toJson(self.a) catch "null";
        const call = std.fmt.allocPrint(self.a, "{{\"tool\":{f},\"args\":{s}}}", .{ std.json.fmt(req.tool, .{}), args }) catch return;
        self.calls.append(self.a, call) catch {};
        rt.completeTool(req.id, .{ .ok = result }) catch {};
    }

    fn onAction(ptr: ?*anyopaque, event: *const openui.runtime.ActionEvent) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr.?));
        var aw: std.Io.Writer.Allocating = .init(self.a);
        event.writeJson(&aw.writer) catch return;
        self.events.append(self.a, aw.written()) catch {};
    }
};

const Handler = union(enum) {
    click: struct { label: []const u8, form: ?[]const u8, action: Value },
    input: struct { form: ?[]const u8, name: []const u8, value: Value },
};

fn collect(a: Allocator, v: Value, form: ?[]const u8, out: *std.StringHashMapUnmanaged(Handler)) Allocator.Error!void {
    switch (v) {
        .array => |items| for (items) |item| try collect(a, item, form, out),
        .element => |e| try collectElement(a, e, form, out),
        else => {},
    }
}

fn collectElement(a: Allocator, e: *const Element, form: ?[]const u8, out: *std.StringHashMapUnmanaged(Handler)) Allocator.Error!void {
    const prop = struct {
        fn get(el: *const Element, name: []const u8) Value {
            return el.prop(name) orelse .null;
        }
    }.get;
    const id = e.statement_id orelse "";
    if (std.mem.eql(u8, e.type_name, "Form")) {
        const name = prop(e, "name");
        return collect(a, prop(e, "children"), if (name == .string) name.string else form, out);
    }
    if (std.mem.eql(u8, e.type_name, "Input")) {
        const name = prop(e, "name");
        try out.put(a, id, .{ .input = .{ .form = form, .name = if (name == .string) name.string else "", .value = prop(e, "value") } });
        return;
    }
    if (std.mem.eql(u8, e.type_name, "Button")) {
        const label = prop(e, "label");
        try out.put(a, id, .{ .click = .{ .label = if (label == .string) label.string else "", .form = form, .action = prop(e, "action") } });
        return;
    }
    for (e.props) |f| try collect(a, f.value, form, out);
}

fn field(v: json.Value, key: []const u8) ?json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

const same = @import("conformance.zig").same;

pub fn run(a: Allocator, lib: *const openui.library.Library, program: []const u8, spec_text: []const u8, diffs: *std.ArrayList([]const u8)) !void {
    const spec = try json.parseFromSliceLeaky(json.Value, a, spec_text, .{});
    const steps = field(spec, "interactions").?.array.items;
    const expected = field(spec, "expected") orelse json.Value.null;

    var rec: Recorder = .{ .a = a };
    // Tool steps before the first user step apply before the program mounts.
    var i: usize = 0;
    while (i < steps.len and field(steps[i], "tool") != null) : (i += 1) {
        try rec.tools.put(a, field(steps[i], "tool").?.string, try Value.fromJson(a, field(steps[i], "result").?));
    }

    var rt: Runtime = .init(a, lib, .{
        .tools = .{ .ptr = @ptrCast(&rec), .call = Recorder.callTool },
        .on_action = .{ .ptr = @ptrCast(&rec), .call = Recorder.onAction },
    });
    defer rt.deinit();
    try rt.update(program, false);

    while (i < steps.len) : (i += 1) {
        const s = steps[i];
        if (field(s, "tool")) |t| {
            try rec.tools.put(a, t.string, try Value.fromJson(a, field(s, "result").?));
            continue;
        }
        var handlers: std.StringHashMapUnmanaged(Handler) = .empty;
        if (try rt.tree()) |root| try collectElement(a, root, null, &handlers);
        const typed = field(s, "type");
        const id = if (typed) |t| t.array.items[0].string else field(s, "click").?.string;
        const handler = handlers.get(id) orelse {
            try diffs.append(a, try std.fmt.allocPrint(a, "step {d}: nothing rendered for {s}", .{ i, id }));
            break;
        };
        switch (handler) {
            .input => |in| {
                if (typed == null) continue;
                const text: Value = .{ .string = typed.?.array.items[1].string };
                if (in.value == .binding) try rt.setBinding(in.value.binding, text) else try rt.setField(in.form, "input", in.name, text);
            },
            .click => |c| if (typed == null) try rt.triggerAction(c.label, c.form, c.action),
        }
    }

    // Each expected event is compared on the keys it lists; null means absent or null.
    const want_events: []const json.Value = if (field(expected, "events")) |e| e.array.items else &.{};
    var got_events: std.ArrayList(json.Value) = .empty;
    for (rec.events.items) |e| try got_events.append(a, try json.parseFromSliceLeaky(json.Value, a, e, .{}));
    var events_ok = want_events.len == got_events.items.len;
    if (events_ok) for (want_events, got_events.items) |w, g| {
        var it = w.object.iterator();
        while (it.next()) |kv| {
            const got = field(g, kv.key_ptr.*) orelse json.Value.null;
            if (!same(kv.value_ptr.*, got)) events_ok = false;
        }
    };
    if (!events_ok) try diffs.append(a, try std.fmt.allocPrint(a, "events: expected {s}, got [{s}]", .{
        try json.Stringify.valueAlloc(a, want_events, .{}),
        try std.mem.join(a, ",", rec.events.items),
    }));

    if (field(expected, "state")) |state| {
        var it = state.object.iterator();
        while (it.next()) |kv| {
            const got = if (rt.store.get(kv.key_ptr.*)) |v| try json.parseFromSliceLeaky(json.Value, a, try v.toJson(a), .{}) else json.Value.null;
            if (!same(kv.value_ptr.*, got)) try diffs.append(a, try std.fmt.allocPrint(a, "state {s}: expected {s}, got {s}", .{
                kv.key_ptr.*,
                try json.Stringify.valueAlloc(a, kv.value_ptr.*, .{}),
                try json.Stringify.valueAlloc(a, got, .{}),
            }));
        }
    }

    // Consecutive identical calls count once.
    if (field(expected, "toolCalls")) |want| {
        var calls: std.ArrayList(json.Value) = .empty;
        for (rec.calls.items, 0..) |c, k| {
            if (k > 0 and std.mem.eql(u8, c, rec.calls.items[k - 1])) continue;
            try calls.append(a, try json.parseFromSliceLeaky(json.Value, a, c, .{}));
        }
        var arr: json.Array = .init(a);
        try arr.appendSlice(calls.items);
        if (!same(want, .{ .array = arr })) try diffs.append(a, try std.fmt.allocPrint(a, "toolCalls: expected {s}, got [{s}]", .{
            try json.Stringify.valueAlloc(a, want, .{}),
            try std.mem.join(a, ",", rec.calls.items),
        }));
    }
}
