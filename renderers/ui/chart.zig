//! The chart data model for `Chart(type, data, x?, series?, format?, stacked?, height?)`.
//!
//! `data` is rows of objects. `x` names the category key (a number key for scatter);
//! `series` names the value keys, by default every number key. While a response streams,
//! rows arrive one by one and the last row may be half-written, so everything here
//! tolerates missing and non-numeric cells. Axes use "nice" round ticks so the scale
//! stays stable as values grow.

const std = @import("std");
const Allocator = std.mem.Allocator;
const openui = @import("openui");
const Value = openui.value.Value;
const Element = openui.value.Element;
const props = @import("props.zig");

pub const Kind = enum { bar, line, area, pie, donut, scatter };
pub const Format = enum { number, percent };

pub const Chart = struct {
    kind: Kind,
    /// Category labels, one per row (scatter: the x values as text).
    categories: []const []const u8,
    /// The x values as numbers (scatter), else the row index.
    xs: []const f64,
    series: []const Series,
    stacked: bool,
    format: Format,
    /// Requested plot height in pixels, when given.
    height: ?f64,

    pub const Series = struct {
        name: []const u8,
        values: []const f64,
    };

    /// The value range to plot: includes 0, and stacked sums when stacked.
    pub fn range(c: *const Chart) struct { min: f64, max: f64 } {
        var lo: f64 = 0;
        var hi: f64 = 0;
        for (0..c.categories.len) |i| {
            var pos: f64 = 0;
            var neg: f64 = 0;
            for (c.series) |s| {
                const v = s.values[i];
                if (c.stacked) {
                    if (v >= 0) pos += v else neg += v;
                } else {
                    hi = @max(hi, v);
                    lo = @min(lo, v);
                }
            }
            if (c.stacked) {
                hi = @max(hi, pos);
                lo = @min(lo, neg);
            }
        }
        if (hi == lo) hi = lo + 1;
        return .{ .min = lo, .max = hi };
    }

    /// The x range of a scatter chart.
    pub fn xRange(c: *const Chart) struct { min: f64, max: f64 } {
        if (c.xs.len == 0) return .{ .min = 0, .max = 1 };
        var lo = c.xs[0];
        var hi = c.xs[0];
        for (c.xs) |x| {
            lo = @min(lo, x);
            hi = @max(hi, x);
        }
        if (hi == lo) hi = lo + 1;
        return .{ .min = lo, .max = hi };
    }

    /// Pie and donut slices: the first series' value per category.
    pub fn slices(c: *const Chart) []const f64 {
        if (c.series.len == 0) return &.{};
        return c.series[0].values;
    }

    pub fn total(c: *const Chart) f64 {
        var t: f64 = 0;
        for (c.slices()) |v| t += @max(0, v);
        return t;
    }
};

fn numeric(v: Value) ?f64 {
    return switch (v) {
        .number => |x| if (std.math.isFinite(x)) x else null,
        .string => |s| blk: {
            const x = openui.ecma.stringToNumber(s);
            break :blk if (std.math.isFinite(x) and s.len > 0) x else null;
        },
        else => null,
    };
}

/// Reads a Chart element. Allocations go to `arena`.
pub fn read(arena: Allocator, e: *const Element) Allocator.Error!Chart {
    const kind = props.choice(Kind, e, "type", .bar);
    const rows = props.list(e, "data");

    // The category key: as given, else the first key holding text.
    var x_key = props.string(e, "x");
    if (x_key == null) for (rows) |row| {
        if (row != .object) continue;
        for (row.object) |f| if (f.value == .string) {
            x_key = f.key;
            break;
        };
        if (x_key != null) break;
    };

    // The series: as given, else every key holding numbers, in first-seen order.
    var names: std.ArrayList([]const u8) = .empty;
    for (props.list(e, "series")) |s| if (s == .string) try names.append(arena, s.string);
    if (names.items.len == 0) for (rows) |row| {
        if (row != .object) continue;
        for (row.object) |f| {
            if (x_key) |xk| if (std.mem.eql(u8, f.key, xk)) continue;
            if (f.value != .number) continue;
            for (names.items) |n| {
                if (std.mem.eql(u8, n, f.key)) break;
            } else try names.append(arena, f.key);
        }
    };

    var categories: std.ArrayList([]const u8) = .empty;
    var xs: std.ArrayList(f64) = .empty;
    const columns = try arena.alloc(std.ArrayList(f64), names.items.len);
    for (columns) |*col| col.* = .empty;

    for (rows, 0..) |row, i| {
        if (row != .object) continue;
        const xv: Value = if (x_key) |k| row.get(k) orelse .null else .null;
        try categories.append(arena, if (xv == .null) try std.fmt.allocPrint(arena, "{d}", .{i + 1}) else props.display(xv, arena));
        try xs.append(arena, numeric(xv) orelse @as(f64, @floatFromInt(i)));
        for (names.items, columns) |name, *col| {
            try col.append(arena, if (row.get(name)) |v| numeric(v) orelse 0 else 0);
        }
    }

    const series = try arena.alloc(Chart.Series, names.items.len);
    for (series, names.items, columns) |*s, name, col| s.* = .{ .name = name, .values = col.items };
    return .{
        .kind = kind,
        .categories = categories.items,
        .xs = xs.items,
        .series = series,
        .stacked = props.boolean(e, "stacked") and (kind == .bar or kind == .area),
        .format = props.choice(Format, e, "format", .number),
        .height = props.number(e, "height"),
    };
}

pub const Ticks = struct {
    min: f64,
    max: f64,
    step: f64,

    pub fn count(t: Ticks) usize {
        return @intFromFloat(@round((t.max - t.min) / t.step) + 1);
    }

    pub fn at(t: Ticks, i: usize) f64 {
        return t.min + t.step * @as(f64, @floatFromInt(i));
    }
};

/// Round axis ticks covering [lo, hi] in about `want` steps of 1, 2, 2.5 or 5 × 10ⁿ.
pub fn niceTicks(lo: f64, hi: f64, want: usize) Ticks {
    const span = @max(hi - lo, 1e-9);
    const raw = span / @as(f64, @floatFromInt(@max(want, 1)));
    const mag = std.math.pow(f64, 10, @floor(std.math.log10(raw)));
    const steps = [_]f64{ 1, 2, 2.5, 5, 10 };
    var step = mag * 10;
    for (steps) |s| if (raw <= s * mag) {
        step = s * mag;
        break;
    };
    return .{ .min = @floor(lo / step) * step, .max = @ceil(hi / step) * step, .step = step };
}

/// A compact label for an axis or a tooltip: 950, 1.2k, 3.4M, 0.25.
pub fn formatCompact(buf: []u8, x: f64) []const u8 {
    const a = @abs(x);
    const fmtd = if (a >= 1e9)
        std.fmt.bufPrint(buf, "{d:.1}B", .{x / 1e9})
    else if (a >= 1e6)
        std.fmt.bufPrint(buf, "{d:.1}M", .{x / 1e6})
    else if (a >= 1e4)
        std.fmt.bufPrint(buf, "{d:.1}k", .{x / 1e3})
    else
        return openui.ecma.numberToString(buf, @round(x * 100) / 100);
    const s = fmtd catch return "";
    // "1.0k" reads better as "1k".
    if (std.mem.indexOf(u8, s, ".0")) |dot| {
        if (dot + 3 == s.len) {
            buf[dot] = s[s.len - 1];
            return buf[0 .. dot + 1];
        }
    }
    return s;
}

test "a chart reads its rows, tolerating a half-written last row" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lib = try openui.library.Library.fromSpecJson(std.testing.allocator, "{\"schema\":{}}");
    defer lib.deinit();
    const node = try openui.expr.parseSource(a, "[{day: \"Mon\", temp: 21, feels: 20}, {day: \"Tue\", temp: 23}]");
    const ctx: openui.eval.Context = .{ .arena = a, .lib = &lib };
    const data = try openui.eval.evaluate(&ctx, node);
    var el: Element = .{ .type_name = "Chart", .props = &.{ .{ .key = "type", .value = .{ .string = "area" } }, .{ .key = "data", .value = data } } };
    const c = try read(a, &el);
    try std.testing.expectEqual(Kind.area, c.kind);
    try std.testing.expectEqual(@as(usize, 2), c.categories.len);
    try std.testing.expectEqualStrings("Tue", c.categories[1]);
    try std.testing.expectEqual(@as(usize, 2), c.series.len);
    try std.testing.expectEqual(@as(f64, 0), c.series[1].values[1]); // missing cell
}

test "nice ticks and compact labels" {
    const t = niceTicks(0, 29, 4);
    try std.testing.expectEqual(@as(f64, 10), t.step);
    try std.testing.expectEqual(@as(f64, 30), t.max);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("12.5k", formatCompact(&buf, 12500));
    try std.testing.expectEqualStrings("20k", formatCompact(&buf, 20000));
    try std.testing.expectEqualStrings("950", formatCompact(&buf, 950));
    try std.testing.expectEqualStrings("0.25", formatCompact(&buf, 0.25));
}
