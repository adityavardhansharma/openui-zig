//! Errors and their wire shape (language.md, sections 8.2 and 8.3).
//!
//! A mistake removes the smallest unit (a prop, a component, a statement) and is
//! reported; everything else renders. Errors cross the wire in one JSON shape, ready to
//! paste into a model conversation.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Code = enum {
    unknown_component,
    missing_required,
    null_required,
    type_mismatch,
    excess_args,
    inline_reserved,
    unknown_function,
    query_cycle,
    no_root,
    parse_failed,
    parse_exception,
    runtime_error,
    render_error,
    tool_not_found,
    tool_error,
    mcp_error,

    /// The wire name: `unknown-component`, `no-root`, ...
    pub fn name(c: Code) []const u8 {
        return switch (c) {
            inline else => |tag| comptime blk: {
                const raw = @tagName(tag);
                var out: [raw.len]u8 = undefined;
                for (raw, 0..) |ch, i| out[i] = if (ch == '_') '-' else ch;
                const final = out;
                break :blk &final;
            },
        };
    }

    pub fn fromName(s: []const u8) ?Code {
        for (std.enums.values(Code)) |c| if (std.mem.eql(u8, c.name(), s)) return c;
        return null;
    }
};

pub const Source = enum { parser, runtime, query, mutation };

pub const Error = struct {
    source: Source = .parser,
    code: Code,
    message: []const u8,
    statement_id: ?[]const u8 = null,
    component: ?[]const u8 = null,
    /// A JSON pointer to the prop, e.g. `/labels`.
    path: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    /// A short signature, or the available names for an unknown name.
    hint: ?[]const u8 = null,
    /// Set on errors the page renders through (the fallback-entry `no-root`).
    warning: bool = false,

    /// Fatal errors mean nothing renders.
    pub fn isFatal(e: Error) bool {
        return switch (e.code) {
            .parse_failed, .parse_exception => true,
            .no_root => !e.warning,
            else => false,
        };
    }

    pub fn writeJson(e: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try s.objectField("source");
        try s.write(@tagName(e.source));
        try s.objectField("code");
        try s.write(e.code.name());
        if (e.statement_id) |v| {
            try s.objectField("statementId");
            try s.write(v);
        }
        if (e.component) |v| if (v.len > 0) {
            try s.objectField("component");
            try s.write(v);
        };
        if (e.path) |v| if (v.len > 0) {
            try s.objectField("path");
            try s.write(v);
        };
        if (e.tool_name) |v| {
            try s.objectField("toolName");
            try s.write(v);
        }
        try s.objectField("message");
        try s.write(e.message);
        if (e.hint) |v| {
            try s.objectField("hint");
            try s.write(v);
        }
        if (e.warning) {
            try s.objectField("severity");
            try s.write("warning");
        }
        try s.endObject();
    }
};

/// Writes an error list as a JSON array.
pub fn writeJsonList(list: []const Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (list, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try e.writeJson(w);
    }
    try w.writeByte(']');
}

test "codes print their wire names" {
    try std.testing.expectEqualStrings("unknown-component", Code.unknown_component.name());
    try std.testing.expectEqualStrings("no-root", Code.no_root.name());
    try std.testing.expectEqual(Code.tool_not_found, Code.fromName("tool-not-found").?);
}

test "the error object shape" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const e: Error = .{
        .code = .missing_required,
        .statement_id = "chart",
        .component = "BarChart",
        .path = "/labels",
        .message = "missing required field \"/labels\"",
        .hint = "BarChart(labels*, series*)",
    };
    try e.writeJson(&w);
    try std.testing.expectEqualStrings(
        \\{"source":"parser","code":"missing-required","statementId":"chart","component":"BarChart","path":"/labels","message":"missing required field \"/labels\"","hint":"BarChart(labels*, series*)"}
    , w.buffered());
}
