//! The state store (language.md, section 5.1): a flat map from `$name` (and form names)
//! to values, scoped to one rendered program.
//!
//! Declared defaults are "pristine": a later parse may replace them (a default read from
//! a truncated statement while streaming). A value the user or an action wrote is never
//! overwritten by a parse, and parsing never deletes a key. The store owns deep copies
//! of its values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Field = value_mod.Field;

pub const Store = struct {
    gpa: Allocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    /// Bumped on every change, so readers can tell when to re-render.
    version: u64 = 0,

    const Entry = struct {
        value: Value,
        pristine: bool,
    };

    pub fn init(gpa: Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Store) void {
        for (s.entries.keys(), s.entries.values()) |k, e| {
            s.gpa.free(k);
            e.value.deinit(s.gpa);
        }
        s.entries.deinit(s.gpa);
        s.* = undefined;
    }

    pub fn get(s: *const Store, name: []const u8) ?Value {
        const e = s.entries.get(name) orelse return null;
        return e.value;
    }

    pub fn contains(s: *const Store, name: []const u8) bool {
        return s.entries.contains(name);
    }

    /// Stores a deep copy. Only data is stored: component instances, plans, and
    /// expressions store as null.
    fn put(s: *Store, name: []const u8, v: Value, pristine: bool) Allocator.Error!void {
        const copy = try sanitize(s.gpa, v);
        const gop = try s.entries.getOrPut(s.gpa, name);
        if (gop.found_existing) {
            gop.value_ptr.value.deinit(s.gpa);
        } else {
            gop.key_ptr.* = s.gpa.dupe(u8, name) catch |e| {
                s.entries.orderedRemoveAt(gop.index);
                copy.deinit(s.gpa);
                return e;
            };
        }
        gop.value_ptr.* = .{ .value = copy, .pristine = pristine };
        s.version += 1;
    }

    /// Writes a value. A user write clears `pristine`; `@Reset` restores a pristine default.
    pub fn set(s: *Store, name: []const u8, v: Value, pristine: bool) Allocator.Error!void {
        if (s.entries.getPtr(name)) |e| {
            if (e.value.deepEquals(v)) {
                e.pristine = pristine;
                return;
            }
        }
        try s.put(name, v, pristine);
    }

    /// Applies declared defaults: missing keys are added, pristine ones replaced.
    pub fn applyDefaults(s: *Store, defaults: []const Field) Allocator.Error!void {
        for (defaults) |f| {
            if (s.entries.getPtr(f.key)) |e| {
                if (!e.pristine or e.value.deepEquals(f.value)) continue;
            }
            try s.put(f.key, f.value, true);
        }
    }

    /// Applies persisted state from the host over the defaults (not pristine).
    pub fn restore(s: *Store, state: []const Field) Allocator.Error!void {
        for (state) |f| try s.set(f.key, f.value, false);
    }

    /// The whole store as an object (borrowed; valid until the next write).
    pub fn snapshot(s: *const Store, arena: Allocator) Allocator.Error!Value {
        const out = try arena.alloc(Field, s.entries.count());
        for (s.entries.keys(), s.entries.values(), out) |k, e, *o| o.* = .{ .key = k, .value = e.value };
        return .{ .object = out };
    }
};

/// A deep copy with non-data values (components, plans, expressions) replaced by null.
fn sanitize(gpa: Allocator, v: Value) Allocator.Error!Value {
    return switch (v) {
        .element, .plan, .binding, .expr => .null,
        .string => |str| .{ .string = try gpa.dupe(u8, str) },
        .array => |items| blk: {
            const out = try gpa.alloc(Value, items.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |x| x.deinit(gpa);
                gpa.free(out);
            }
            for (items, out) |item, *o| {
                o.* = try sanitize(gpa, item);
                done += 1;
            }
            break :blk .{ .array = out };
        },
        .object => |fields| blk: {
            const out = try gpa.alloc(Field, fields.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |x| {
                    gpa.free(x.key);
                    x.value.deinit(gpa);
                }
                gpa.free(out);
            }
            for (fields, out) |f, *o| {
                const key = try gpa.dupe(u8, f.key);
                o.* = .{ .key = key, .value = sanitize(gpa, f.value) catch |e| {
                    gpa.free(key);
                    return e;
                } };
                done += 1;
            }
            break :blk .{ .object = out };
        },
        else => v,
    };
}

test "defaults are pristine until the user writes" {
    var s: Store = .init(std.testing.allocator);
    defer s.deinit();
    try s.applyDefaults(&.{.{ .key = "$q", .value = .{ .string = "a" } }});
    try s.applyDefaults(&.{.{ .key = "$q", .value = .{ .string = "ab" } }}); // the statement grew
    try std.testing.expectEqualStrings("ab", s.get("$q").?.string);
    try s.set("$q", .{ .string = "user" }, false);
    try s.applyDefaults(&.{.{ .key = "$q", .value = .{ .string = "abc" } }});
    try std.testing.expectEqualStrings("user", s.get("$q").?.string);
    const fields = [_]Field{.{ .key = "email", .value = .{ .string = "x" } }};
    try s.set("contact", .{ .object = &fields }, false);
    try std.testing.expectEqualStrings("x", s.get("contact").?.get("email").?.string);
}
