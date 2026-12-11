//! A three-row block font for big numbers: `Title("$12.4k", "2xl")`, timers, metrics.
//! The spec gives `2xl` and `3xl` titles to big numbers; in a terminal the honest way to
//! make a number big is to draw it with blocks.

const std = @import("std");
const render = @import("render.zig");
const Style = @import("screen.zig").Style;

const Glyph = struct { ch: u21, rows: [3][]const u8 };

const glyphs = [_]Glyph{
    .{ .ch = '0', .rows = .{ "█▀█", "█ █", "█▄█" } },
    .{ .ch = '1', .rows = .{ "▀█ ", " █ ", "▄█▄" } },
    .{ .ch = '2', .rows = .{ "▀▀█", "▄▀▀", "█▄▄" } },
    .{ .ch = '3', .rows = .{ "▀▀█", " ▀█", "▄▄█" } },
    .{ .ch = '4', .rows = .{ "█ █", "▀▀█", "  █" } },
    .{ .ch = '5', .rows = .{ "█▀▀", "▀▀█", "▄▄█" } },
    .{ .ch = '6', .rows = .{ "█▀▀", "█▀█", "█▄█" } },
    .{ .ch = '7', .rows = .{ "▀▀█", "  █", "  █" } },
    .{ .ch = '8', .rows = .{ "█▀█", "█▀█", "█▄█" } },
    .{ .ch = '9', .rows = .{ "█▀█", "▀▀█", "▄▄█" } },
    .{ .ch = '.', .rows = .{ " ", " ", "▄" } },
    .{ .ch = ',', .rows = .{ " ", " ", "▖" } },
    .{ .ch = ':', .rows = .{ " ", "▪", "▪" } },
    .{ .ch = '%', .rows = .{ "▀ █", " █ ", "█ ▄" } },
    .{ .ch = 0xB0, .rows = .{ "°", " ", " " } },
    .{ .ch = '$', .rows = .{ "▄█▄", "▀█▄", "▀█▀" } },
    .{ .ch = 0x20AC, .rows = .{ "▄▀▀", "█▀ ", "▀▄▄" } },
    .{ .ch = '-', .rows = .{ "   ", "▀▀▀", "   " } },
    .{ .ch = '+', .rows = .{ " ▄ ", "▀█▀", "   " } },
    .{ .ch = '/', .rows = .{ "  █", " █ ", "█  " } },
    .{ .ch = ' ', .rows = .{ " ", " ", " " } },
    .{ .ch = 'k', .rows = .{ "█  ", "█▄▀", "█ █" } },
    .{ .ch = 'K', .rows = .{ "█ █", "██ ", "█ █" } },
    .{ .ch = 'M', .rows = .{ "█▄ ▄█", "█ ▀ █", "█   █" } },
    .{ .ch = 'B', .rows = .{ "█▀▄", "█▀▄", "█▄▀" } },
    .{ .ch = 'x', .rows = .{ "   ", "▀▄▀", "▀ ▀" } },
};

fn find(cp: u21) ?*const Glyph {
    for (&glyphs) |*g| if (g.ch == cp) return g;
    return null;
}

fn glyphWidth(g: *const Glyph) usize {
    return @import("screen.zig").textWidth(g.rows[0]);
}

/// Sizes that get the big font.
pub fn wants(size: []const u8) bool {
    return std.mem.eql(u8, size, "2xl") or std.mem.eql(u8, size, "3xl");
}

/// True when every character has a glyph and at least one is a digit.
pub fn canRender(s: []const u8) bool {
    if (s.len == 0 or s.len > 16) return false;
    var digit = false;
    var it = std.unicode.Utf8View.init(s) catch return false;
    var i = it.iterator();
    while (i.nextCodepoint()) |cp| {
        if (find(cp) == null) return false;
        if (cp >= '0' and cp <= '9') digit = true;
    }
    return digit;
}

/// Narrow punctuation sits against its neighbors: `1.28` reads as one number.
fn tight(cp: u21) bool {
    return cp == '.' or cp == ',' or cp == 0xB0;
}

/// The gap before a glyph that follows `prev`.
fn gapBefore(prev: ?u21, cp: u21) usize {
    const p = prev orelse return 0;
    return if (tight(p) or tight(cp)) 0 else 1;
}

pub fn width(s: []const u8) usize {
    var w: usize = 0;
    var prev: ?u21 = null;
    var i = (std.unicode.Utf8View.init(s) catch return 0).iterator();
    while (i.nextCodepoint()) |cp| {
        const g = find(cp) orelse continue;
        w += glyphWidth(g) + gapBefore(prev, cp);
        prev = cp;
    }
    return w;
}

/// Draws `s` in the block font at (x, y); returns the height (3).
pub fn draw(f: *render.Frame, x: i32, y: i32, s: []const u8, st: Style) i32 {
    var cx = x;
    var prev: ?u21 = null;
    var i = (std.unicode.Utf8View.init(s) catch return 0).iterator();
    while (i.nextCodepoint()) |cp| {
        const g = find(cp) orelse continue;
        cx += @intCast(gapBefore(prev, cp));
        for (g.rows, 0..) |row, ry| _ = render.text(f, cx, y + @as(i32, @intCast(ry)), row, cx + 8, st);
        cx += @intCast(glyphWidth(g));
        prev = cp;
    }
    return 3;
}

test "big font coverage" {
    try std.testing.expect(canRender("$12.4k"));
    try std.testing.expect(canRender("22°"));
    try std.testing.expect(!canRender("Hello"));
    try std.testing.expectEqual(@as(usize, 11), width("10%")); // three 3-wide glyphs and two gaps
    try std.testing.expectEqual(@as(usize, 7), width("1.2")); // the dot hugs its digits
}
