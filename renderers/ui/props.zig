//! Typed access to the props of an evaluated element, for renderers.
//!
//! Props arrive as `Value`s that the parser has validated against the library, but a
//! renderer must still be defensive: while a response streams, an optional prop may be
//! missing and a string may be half-written. Every accessor returns a usable default.

const std = @import("std");
const openui = @import("openui");
const Value = openui.value.Value;
const Element = openui.value.Element;

pub fn get(e: *const Element, name: []const u8) Value {
    return e.prop(name) orelse .null;
}

pub fn string(e: *const Element, name: []const u8) ?[]const u8 {
    const v = get(e, name);
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn stringOr(e: *const Element, name: []const u8, default: []const u8) []const u8 {
    return string(e, name) orelse default;
}

pub fn number(e: *const Element, name: []const u8) ?f64 {
    return switch (get(e, name)) {
        .number => |x| if (std.math.isFinite(x)) x else null,
        else => null,
    };
}

pub fn numberOr(e: *const Element, name: []const u8, default: f64) f64 {
    return number(e, name) orelse default;
}

pub fn boolean(e: *const Element, name: []const u8) bool {
    return get(e, name).truthy();
}

/// An enum prop by its string value, or `default`.
pub fn choice(comptime E: type, e: *const Element, name: []const u8, default: E) E {
    const s = string(e, name) orelse return default;
    return std.meta.stringToEnum(E, s) orelse default;
}

/// The items of a list prop (an empty list when absent or not a list).
pub fn list(e: *const Element, name: []const u8) []const Value {
    return switch (get(e, name)) {
        .array => |items| items,
        else => &.{},
    };
}

/// The child elements of a list prop, skipping data and nulls.
pub const Children = struct {
    items: []const Value,
    i: usize = 0,

    pub fn next(c: *Children) ?*Element {
        while (c.i < c.items.len) {
            const v = c.items[c.i];
            c.i += 1;
            if (v == .element) return v.element;
        }
        return null;
    }

    pub fn count(c: Children) usize {
        var n: usize = 0;
        for (c.items) |v| {
            if (v == .element) n += 1;
        }
        return n;
    }
};

pub fn children(e: *const Element, name: []const u8) Children {
    return .{ .items = list(e, name) };
}

/// A stable key for an element at a tree position: its statement name when it has one,
/// else its path. Animation and widget state are keyed by it, so they survive re-parses
/// while a response streams.
pub fn key(buf: []u8, parent: []const u8, e: *const Element, index: usize) []const u8 {
    if (e.statement_id) |id| return std.fmt.bufPrint(buf, "{s}", .{id}) catch id;
    return std.fmt.bufPrint(buf, "{s}/{d}{s}", .{ parent, index, e.type_name }) catch parent;
}

/// Display text for a value in a table cell or a label.
pub fn display(v: Value, arena: std.mem.Allocator) []const u8 {
    return switch (v) {
        .null => "",
        .string => |s| s,
        else => v.toString(arena) catch "",
    };
}
