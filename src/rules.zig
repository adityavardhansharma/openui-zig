//! Form validation rules (language.md, section 5.4).
//!
//! Rules are an object argument on input components, for example
//! `{ required: true, email: true, maxLength: 80 }`. The first failing rule gives the
//! field its error; every rule except `required` skips empty values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ecma = @import("ecma.zig");
const regex = @import("regex.zig");
const Value = @import("value.zig").Value;

pub const Rule = struct {
    name: []const u8,
    arg: ?Value = null,
};

/// Reads a rules object. Keys set to `false` or `null` are skipped; `true` is a rule
/// without an argument.
pub fn parse(arena: Allocator, rules: Value) Allocator.Error![]const Rule {
    if (rules != .object) return &.{};
    var out: std.ArrayList(Rule) = .empty;
    for (rules.object) |f| {
        switch (f.value) {
            .null => continue,
            .boolean => |b| if (b) try out.append(arena, .{ .name = f.key }),
            else => try out.append(arena, .{ .name = f.key, .arg = f.value }),
        }
    }
    return out.items;
}

/// Null, `""`, an empty array, an empty object, or a form field `{ value }` holding one.
pub fn isEmpty(v: Value) bool {
    return switch (v) {
        .null => true,
        .string => |s| s.len == 0,
        .array => |items| items.len == 0,
        .object => |fields| if (v.get("value")) |inner| isEmpty(inner) else fields.len == 0,
        else => false,
    };
}

/// ECMAScript `Number(x)`.
fn jsNumber(v: Value) f64 {
    return switch (v) {
        .number => |x| x,
        .string => |s| ecma.stringToNumber(s),
        .boolean => |b| if (b) 1 else 0,
        .null => 0,
        else => std.math.nan(f64),
    };
}

fn utf16Length(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = ecma.decodeAt(s, i);
        n += if (d.cp > 0xFFFF) 2 else 1;
        i += d.len;
    }
    return n;
}

/// An absolute URL with a scheme and a host.
pub fn isUrl(s: []const u8) bool {
    const uri = std.Uri.parse(s) catch return false;
    if (uri.scheme.len == 0) return false;
    const host = uri.host orelse return false;
    return switch (host) {
        .raw => |h| h.len > 0,
        .percent_encoded => |h| h.len > 0,
    };
}

/// Checks a value against one rule; returns the error message, or null when it passes.
pub fn check(arena: Allocator, v: Value, rule: Rule) Allocator.Error!?[]const u8 {
    const name = rule.name;
    if (std.mem.eql(u8, name, "required")) {
        if (isEmpty(v)) return "This field is required";
        // A group of checkboxes: at least one must be on.
        if (v == .object and v.object.len > 0) {
            var all_bool = true;
            var any_on = false;
            for (v.object) |f| {
                if (f.value != .boolean) all_bool = false else if (f.value.boolean) any_on = true;
            }
            if (all_bool and !any_on) return "At least one option is required";
        }
        return null;
    }
    if (isEmpty(v)) return null;
    if (std.mem.eql(u8, name, "email")) {
        if (v != .string) return "Please enter a valid email";
        const ok = (try regex.matches(arena, "^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", v.string)) orelse true;
        return if (ok) null else "Please enter a valid email";
    }
    if (std.mem.eql(u8, name, "url")) {
        if (v != .string or !isUrl(v.string)) return "Please enter a valid URL";
        return null;
    }
    if (std.mem.eql(u8, name, "numeric")) {
        const ok = switch (v) {
            .number => |x| !std.math.isNan(x),
            .string => |s| !std.math.isNan(ecma.parseFloatPrefix(s)) and ecma.trim(s).len > 0,
            else => false,
        };
        return if (ok) null else "Must be a number";
    }
    if (std.mem.eql(u8, name, "min") or std.mem.eql(u8, name, "max")) {
        const n = if (v == .number) v.number else ecma.parseFloatPrefix(try v.toString(arena));
        if (std.math.isNan(n)) return null;
        const bound = jsNumber(rule.arg orelse .null);
        if (std.mem.eql(u8, name, "min")) {
            return if (n >= bound) null else try std.fmt.allocPrint(arena, "Must be at least {f}", .{fmtNumber(bound)});
        }
        return if (n <= bound) null else try std.fmt.allocPrint(arena, "Must be no more than {f}", .{fmtNumber(bound)});
    }
    if (std.mem.eql(u8, name, "minLength") or std.mem.eql(u8, name, "maxLength")) {
        if (v != .string) return null;
        const len: f64 = @floatFromInt(utf16Length(v.string));
        const bound = jsNumber(rule.arg orelse .null);
        if (std.mem.eql(u8, name, "minLength")) {
            return if (len >= bound) null else try std.fmt.allocPrint(arena, "Must be at least {f} characters", .{fmtNumber(bound)});
        }
        return if (len <= bound) null else try std.fmt.allocPrint(arena, "Must be no more than {f} characters", .{fmtNumber(bound)});
    }
    if (std.mem.eql(u8, name, "pattern")) {
        const arg = rule.arg orelse return null;
        if (v != .string or arg != .string) return null;
        const ok = (try regex.matches(arena, arg.string, v.string)) orelse true; // an invalid pattern passes
        return if (ok) null else "Invalid format";
    }
    return null; // unknown rules are ignored
}

/// Runs every rule; the first failure is the field's error.
pub fn validate(arena: Allocator, v: Value, rules: []const Rule) Allocator.Error!?[]const u8 {
    for (rules) |r| if (try check(arena, v, r)) |message| return message;
    return null;
}

const NumberFormat = struct {
    x: f64,
    pub fn format(self: NumberFormat, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try ecma.formatNumber(w, self.x);
    }
};

fn fmtNumber(x: f64) NumberFormat {
    return .{ .x = x };
}

test "rule semantics" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expect((try check(a, .{ .string = "" }, .{ .name = "required" })) != null);
    try t.expect((try check(a, .{ .string = "" }, .{ .name = "email" })) == null);
    try t.expect((try check(a, .{ .string = "12abc" }, .{ .name = "numeric" })) == null);
    try t.expect((try check(a, .{ .string = "abc" }, .{ .name = "numeric" })) != null);
    try t.expect((try check(a, .{ .string = "openui.com" }, .{ .name = "url" })) != null);
    try t.expect((try check(a, .{ .string = "https://openui.com/x" }, .{ .name = "url" })) == null);
    try t.expectEqualStrings("Must be at least 5", (try check(a, .{ .number = 4 }, .{ .name = "min", .arg = .{ .number = 5 } })).?);
    try t.expect((try check(a, .{ .array = &.{} }, .{ .name = "minLength", .arg = .{ .number = 3 } })) == null);
}
