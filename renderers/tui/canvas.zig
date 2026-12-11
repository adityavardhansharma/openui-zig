//! A braille canvas: each terminal cell is a 2×4 grid of dots (U+2800 to U+28FF), so
//! lines, areas, pies, and drawings get eight times the cell resolution. Each dot keeps
//! the color last drawn on it; a cell shows the color of its most recent dot.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rgb = @import("openui-ui").color.Rgb;
const Screen = @import("screen.zig").Screen;

pub const Canvas = struct {
    /// Size in dots.
    width: usize,
    height: usize,
    dots: []?Rgb,

    pub fn init(a: Allocator, cols: usize, rows: usize) Allocator.Error!Canvas {
        const w = cols * 2;
        const h = rows * 4;
        const dots = try a.alloc(?Rgb, w * h);
        @memset(dots, null);
        return .{ .width = w, .height = h, .dots = dots };
    }

    pub fn set(c: *Canvas, x: f64, y: f64, rgb: Rgb) void {
        if (!(x >= 0 and y >= 0)) return;
        const xi: usize = @intFromFloat(@floor(x));
        const yi: usize = @intFromFloat(@floor(y));
        if (xi >= c.width or yi >= c.height) return;
        c.dots[yi * c.width + xi] = rgb;
    }

    /// A line between two dots (Bresenham).
    pub fn line(c: *Canvas, x0f: f64, y0f: f64, x1f: f64, y1f: f64, rgb: Rgb) void {
        if (!std.math.isFinite(x0f + y0f + x1f + y1f)) return;
        var x0: i64 = @intFromFloat(@round(x0f));
        var y0: i64 = @intFromFloat(@round(y0f));
        const x1: i64 = @intFromFloat(@round(x1f));
        const y1: i64 = @intFromFloat(@round(y1f));
        const dx: i64 = @intCast(@abs(x1 - x0));
        const dy: i64 = -@as(i64, @intCast(@abs(y1 - y0)));
        const sx: i64 = if (x0 < x1) 1 else -1;
        const sy: i64 = if (y0 < y1) 1 else -1;
        var err = dx + dy;
        var guard: usize = 0;
        while (guard < 100_000) : (guard += 1) {
            c.set(@floatFromInt(x0), @floatFromInt(y0), rgb);
            if (x0 == x1 and y0 == y1) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                x0 += sx;
            }
            if (e2 <= dx) {
                err += dx;
                y0 += sy;
            }
        }
    }

    /// Fills a polygon (even-odd rule) by scanlines.
    pub fn fillPolygon(c: *Canvas, xs: []const f64, ys: []const f64, rgb: Rgb) void {
        if (xs.len < 3) return;
        var min_y: f64 = ys[0];
        var max_y: f64 = ys[0];
        for (ys) |y| {
            min_y = @min(min_y, y);
            max_y = @max(max_y, y);
        }
        var y = @max(0, @floor(min_y));
        const end = @min(@as(f64, @floatFromInt(c.height)), @ceil(max_y));
        var crossings: [64]f64 = undefined;
        while (y < end) : (y += 1) {
            const sy = y + 0.5;
            var n: usize = 0;
            var j = xs.len - 1;
            for (0..xs.len) |i| {
                if ((ys[i] > sy) != (ys[j] > sy) and n < crossings.len) {
                    crossings[n] = xs[i] + (sy - ys[i]) / (ys[j] - ys[i]) * (xs[j] - xs[i]);
                    n += 1;
                }
                j = i;
            }
            std.sort.insertion(f64, crossings[0..n], {}, std.sort.asc(f64));
            var k: usize = 0;
            while (k + 1 < n) : (k += 2) {
                var x = @max(0, @ceil(crossings[k] - 0.5));
                while (x < crossings[k + 1] - 0.5 + 1e-9 and x < @as(f64, @floatFromInt(c.width))) : (x += 1) c.set(x, y, rgb);
            }
        }
    }

    /// Fills an ellipse.
    pub fn fillEllipse(c: *Canvas, cx: f64, cy: f64, rx: f64, ry: f64, rgb: Rgb) void {
        if (rx <= 0 or ry <= 0) return;
        var y = @max(0, @floor(cy - ry));
        while (y <= cy + ry and y < @as(f64, @floatFromInt(c.height))) : (y += 1) {
            const dy = (y + 0.5 - cy) / ry;
            if (@abs(dy) > 1) continue;
            const half = rx * @sqrt(1 - dy * dy);
            var x = @max(0, @floor(cx - half));
            while (x <= cx + half and x < @as(f64, @floatFromInt(c.width))) : (x += 1) c.set(x, y, rgb);
        }
    }

    /// Outlines an ellipse.
    pub fn strokeEllipse(c: *Canvas, cx: f64, cy: f64, rx: f64, ry: f64, rgb: Rgb) void {
        const steps: usize = @intFromFloat(@max(16, (rx + ry) * 3));
        var px = cx + rx;
        var py = cy;
        for (1..steps + 1) |i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps)) * std.math.tau;
            const nx = cx + rx * @cos(t);
            const ny = cy + ry * @sin(t);
            c.line(px, py, nx, ny, rgb);
            px = nx;
            py = ny;
        }
    }

    /// Draws the canvas into a screen rectangle starting at cell (`x`, `y`).
    pub fn blit(c: *const Canvas, s: *Screen, x: i32, y: i32, bg: ?Rgb) void {
        // Dot bit positions within a braille cell, by (column, row).
        const bits = [2][4]u8{ .{ 0x01, 0x02, 0x04, 0x40 }, .{ 0x08, 0x10, 0x20, 0x80 } };
        const cols = c.width / 2;
        const rows = c.height / 4;
        for (0..rows) |cy| for (0..cols) |cx| {
            var mask: u8 = 0;
            var rgb: ?Rgb = null;
            for (0..4) |dy| for (0..2) |dx| {
                if (c.dots[(cy * 4 + dy) * c.width + cx * 2 + dx]) |d| {
                    mask |= bits[dx][dy];
                    rgb = d;
                }
            };
            if (mask == 0) continue;
            _ = s.put(x + @as(i32, @intCast(cx)), y + @as(i32, @intCast(cy)), 0x2800 + @as(u21, mask), .{ .fg = rgb.?, .bg = bg });
        };
    }
};

test "lines and fills set dots" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var c = try Canvas.init(arena.allocator(), 4, 2);
    c.line(0, 0, 7, 7, .hex(0xffffff));
    try std.testing.expect(c.dots[0] != null);
    try std.testing.expect(c.dots[7 * 8 + 7] != null);
    c.fillEllipse(4, 4, 3, 3, .hex(0xff0000));
    try std.testing.expect(c.dots[4 * 8 + 4] != null);
}
