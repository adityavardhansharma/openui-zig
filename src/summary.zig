//! The canonical summary of a rendered program (language.md, Appendix B; fixtures
//! README, "How the tree is summarized").
//!
//! It holds only spec concepts: component types and props, resolved values, error codes,
//! unresolved names, orphans, `incomplete`, and state. The conformance runner diffs it
//! against `expected.json`; tools can print it to compare clients.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const eval = @import("eval.zig");
const library = @import("library.zig");
const parser = @import("parser.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Element = value_mod.Element;
const Library = library.Library;
const Writer = std.Io.Writer;

/// Writes a value in summary form. `ctx` evaluates `@Set` values with the state at
/// stream end.
pub fn writeValue(w: *Writer, ctx: *const eval.Context, v: Value) Writer.Error!void {
    switch (v) {
        .element => |e| try writeElement(w, ctx, e),
        .plan => |p| {
            try w.writeAll("{\"actions\":[");
            for (p.steps, 0..) |s, i| {
                if (i > 0) try w.writeByte(',');
                try writeStep(w, ctx, s);
            }
            try w.writeAll("]}");
        },
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(w, ctx, item);
            }
            try w.writeByte(']');
        },
        .object => |fields| {
            try w.writeByte('{');
            for (fields, 0..) |f, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(f.key, .{}, w);
                try w.writeByte(':');
                try writeValue(w, ctx, f.value);
            }
            try w.writeByte('}');
        },
        else => try v.writeJson(w),
    }
}

fn writeElement(w: *Writer, ctx: *const eval.Context, e: *const Element) Writer.Error!void {
    try w.writeAll("{\"type\":");
    try std.json.Stringify.encodeJsonString(e.type_name, .{}, w);
    try w.writeAll(",\"props\":{");
    var first = true;
    for (e.props) |f| {
        // A prop that is null or absent is left out.
        if (f.value == .null or f.value == .expr) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try std.json.Stringify.encodeJsonString(f.key, .{}, w);
        try w.writeByte(':');
        try writeValue(w, ctx, f.value);
    }
    try w.writeAll("}}");
}

fn writeStep(w: *Writer, ctx: *const eval.Context, s: value_mod.Step) Writer.Error!void {
    try w.writeAll("{\"action\":");
    switch (s) {
        .to_assistant => |t| {
            try w.writeAll("\"ToAssistant\",\"args\":[");
            try std.json.Stringify.encodeJsonString(t.message, .{}, w);
            if (t.context) |c| {
                try w.writeByte(',');
                try writeValue(w, ctx, c);
            }
        },
        .open_url => |o| {
            try w.writeAll("\"OpenUrl\",\"args\":[");
            try std.json.Stringify.encodeJsonString(o.url, .{}, w);
        },
        .set => |st| {
            try w.writeAll("\"Set\",\"args\":[");
            try std.json.Stringify.encodeJsonString(st.target, .{}, w);
            try w.writeByte(',');
            const v = eval.evaluate(ctx, st.value) catch return error.WriteFailed;
            try writeValue(w, ctx, v);
        },
        .reset => |r| {
            try w.writeAll("\"Reset\",\"args\":[");
            for (r.targets, 0..) |t, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(t, .{}, w);
            }
        },
        .run => |r| {
            try w.writeAll("\"Run\",\"args\":[");
            try std.json.Stringify.encodeJsonString(r.statement_id, .{}, w);
        },
        .custom => |c| {
            try std.json.Stringify.encodeJsonString(c.name, .{}, w);
            try w.writeAll(",\"args\":[");
            // Arguments in the key order of the action's params.
            const params: []const []const u8 = if (ctx.lib.actions.get(c.name)) |act|
                (if (library.objectField(act.params_schema, "properties")) |p| p.object.keys() else &.{})
            else
                &.{};
            for (params, 0..) |key, i| {
                if (i > 0) try w.writeByte(',');
                const v = for (c.params) |f| {
                    if (std.mem.eql(u8, f.key, key)) break f.value;
                } else Value.null;
                try writeValue(w, ctx, v);
            }
        },
    }
    try w.writeAll("]}");
}

fn writeNames(w: *Writer, names: []const []const u8) Writer.Error!void {
    try w.writeByte('[');
    for (names, 0..) |n, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(n, .{}, w);
    }
    try w.writeByte(']');
}

/// Writes the canonical JSON document of a program: `root`, `errors`, `errorObjects`,
/// `unresolved`, `orphans`, `incomplete`, and `state`.
pub fn writeProgram(
    w: *Writer,
    ctx: *const eval.Context,
    result: *const parser.ParseResult,
    tree: ?*const Element,
    runtime_errors: []const errors.Error,
) Writer.Error!void {
    try w.writeAll("{\"root\":");
    if (tree) |t| try writeElement(w, ctx, t) else try w.writeAll("null");

    try w.writeAll(",\"errors\":[");
    var first = true;
    for ([_][]const errors.Error{ result.errors, runtime_errors }) |list| for (list) |e| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"code\":");
        try std.json.Stringify.encodeJsonString(e.code.name(), .{}, w);
        if (e.statement_id) |id| {
            try w.writeAll(",\"statementId\":");
            try std.json.Stringify.encodeJsonString(id, .{}, w);
        }
        try w.writeByte('}');
    };

    try w.writeAll("],\"errorObjects\":[");
    first = true;
    for ([_][]const errors.Error{ result.errors, runtime_errors }) |list| for (list) |e| {
        if (!first) try w.writeByte(',');
        first = false;
        try e.writeJson(w);
    };

    try w.writeAll("],\"unresolved\":");
    try writeNames(w, result.unresolved);
    try w.writeAll(",\"orphans\":");
    try writeNames(w, result.orphaned);
    try w.print(",\"incomplete\":{},\"state\":{{", .{result.incomplete});
    for (result.state, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(f.key, .{}, w);
        try w.writeByte(':');
        try writeValue(w, ctx, f.value);
    }
    try w.writeAll("}}");
}
