//! The core API in one program: load a library, stream a response, read the tree,
//! answer a tool call, click a button, and print the events and errors a host sees.
//!
//!     zig build run-core
//!
//! Every snippet in the README comes from this file, and CI runs it.

const std = @import("std");
const openui = @import("openui");

// A tiny library: the LibrarySpec JSON a host ships (see libraries/ for a full one).
const spec =
    \\{"root":"Stack","schema":{
    \\ "properties":{"Stack":{"$ref":"#/$defs/Stack"},"Metric":{"$ref":"#/$defs/Metric"},"Button":{"$ref":"#/$defs/Button"}},
    \\ "$defs":{
    \\  "Stack":{"type":"object","properties":{"children":{"type":"array"}},"required":["children"]},
    \\  "Metric":{"type":"object","properties":{"label":{"type":"string"},"value":{"type":"number"}},"required":["label","value"]},
    \\  "Button":{"type":"object","properties":{"label":{"type":"string"},"action":{"$ref":"#/$defs/ActionExpression"}},"required":["label"]},
    \\  "ActionExpression":{"anyOf":[{"type":"object","properties":{"type":{"type":"string"}},"required":["type"]}]}}},
    \\"components":{
    \\ "Stack":{"signature":"Stack(children: any[])","description":"A column"},
    \\ "Metric":{"signature":"Metric(label: string, value: number)","description":"A labeled number"},
    \\ "Button":{"signature":"Button(label: string, action?: ActionExpression)","description":"A button"}}}
;

/// Answers tool calls. Here synchronously; a real host may answer later from its own
/// event loop (a network thread, an MCP client) with `rt.completeTool(id, result)`.
const Tools = struct {
    fn call(_: ?*anyopaque, rt: *openui.runtime.Runtime, req: openui.runtime.ToolRequest) void {
        if (std.mem.eql(u8, req.tool, "orders")) {
            const rows = [_]openui.value.Value{ .{ .number = 120 }, .{ .number = 80 }, .{ .number = 45 } };
            const result = [_]openui.value.Field{.{ .key = "totals", .value = .{ .array = &rows } }};
            rt.completeTool(req.id, .{ .ok = .{ .object = &result } }) catch {};
        } else {
            rt.completeTool(req.id, .{ .not_found = &.{"orders"} }) catch {};
        }
    }
};

/// Receives `@ToAssistant`, `@OpenUrl`, and custom actions.
fn onAction(_: ?*anyopaque, event: *const openui.runtime.ActionEvent) void {
    std.debug.print("event: {s} \"{s}\"\n", .{ event.type, event.human_friendly_message });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // 1. Load the library.
    var lib = try openui.library.Library.fromSpecJson(gpa, spec);
    defer lib.deinit();

    // 2. One runtime per assistant message.
    var rt: openui.runtime.Runtime = .init(gpa, &lib, .{
        .tools = .{ .call = Tools.call },
        .on_action = .{ .call = onAction },
    });
    defer rt.deinit();

    // 3. Stream the response in as it arrives; draw `rt.tree()` after every chunk.
    const chunks = [_][]const u8{
        "root = Stack([revenue, orders, ref",
        "resh])\nrevenue = Metric(\"Revenue\", @Sum(data.tot",
        "als))\norders = Metric(\"Orders\", @Count(data.totals))\n",
        "refresh = Button(\"Refresh\", @Run(data))\ndata = Query(\"orders\", {}, {totals: []})\n",
    };
    for (chunks) |chunk| {
        try rt.push(chunk);
        if (try rt.tree()) |root| std.debug.print("streaming: {d} children\n", .{root.prop("children").?.array.len});
    }

    // 4. End the stream: queries run, actions start working.
    try rt.finish();
    const root = (try rt.tree()).?;
    for (root.prop("children").?.array) |child| {
        const e = child.element;
        if (std.mem.eql(u8, e.type_name, "Metric"))
            std.debug.print("{s}: {d}\n", .{ e.prop("label").?.string, e.prop("value").?.number });
    }

    // 5. A click runs the button's action (here: fetch the query again).
    const button = root.prop("children").?.array[2].element;
    try rt.triggerAction(button.prop("label").?.string, null, button.prop("action") orelse .null);

    // 6. Report errors to the model when the list changes (none here).
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    if (try rt.pollErrors(arena.allocator())) |errs| std.debug.print("{d} errors\n", .{errs.len});

    // 7. The system prompt that teaches a model this library.
    const prompt = try openui.prompt.generate(arena.allocator(), &lib, .{ .tools = &.{.{ .name = "orders" }} });
    std.debug.print("prompt: {d} bytes\n", .{prompt.len});
}
