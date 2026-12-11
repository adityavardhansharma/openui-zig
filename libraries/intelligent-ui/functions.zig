//! Zig implementations of the Intelligent UI functions (`@Upper`, `@Format`, ...).
//! A function without an implementation evaluates to null and reports a runtime error.

const std = @import("std");
const openui = @import("openui");
const Allocator = std.mem.Allocator;
const Value = openui.value.Value;
const Field = openui.value.Field;

fn arg(args: []const Field, name: []const u8) Value {
    for (args) |f| if (std.mem.eql(u8, f.key, name)) return f.value;
    return .null;
}

fn str(a: Allocator, v: Value) Allocator.Error![]const u8 {
    return if (v == .null) "" else v.toString(a);
}

fn upper(_: ?*anyopaque, a: Allocator, args: []const Field) anyerror!Value {
    return .{ .string = try std.ascii.allocUpperString(a, try str(a, arg(args, "text"))) };
}

fn lower(_: ?*anyopaque, a: Allocator, args: []const Field) anyerror!Value {
    return .{ .string = try std.ascii.allocLowerString(a, try str(a, arg(args, "text"))) };
}

pub fn register(lib: *openui.library.Library) !void {
    try lib.setFunction("Upper", .{ .call = upper });
    try lib.setFunction("Lower", .{ .call = lower });
}
