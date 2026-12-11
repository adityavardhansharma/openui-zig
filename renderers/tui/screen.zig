//! A double-buffered cell grid. Drawing writes the back buffer; `flush` writes only the
//! cells that changed since the last frame, in truecolor, so a page that grows by one
//! line per chunk costs one line of output, never a full redraw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("openui-ui").color;
const Rgb = color.Rgb;

pub const Attrs = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    _pad: u3 = 0,
};

pub const Cell = struct {
    /// Up to 4 UTF-8 bytes; the second cell of a wide character is empty.
    bytes: [4]u8 = .{ ' ', 0, 0, 0 },
    len: u3 = 1,
    fg: Rgb,
    bg: Rgb,
    attrs: Attrs = .{},

    fn eql(a: Cell, b: Cell) bool {
        return a.len == b.len and std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]) and a.fg.eql(b.fg) and a.bg.eql(b.bg) and @as(u8, @bitCast(a.attrs)) == @as(u8, @bitCast(b.attrs));
    }
};

pub const Style = struct {
    fg: Rgb,
    bg: ?Rgb = null,
    attrs: Attrs = .{},
};

/// Display width of a code point: 0 for combining marks, 2 for wide and emoji, else 1.
pub fn cpWidth(cp: u21) u2 {
    if (cp == 0) return 0;
    if ((cp >= 0x300 and cp <= 0x36F) or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0xFE00 and cp <= 0xFE0F) or cp == 0x20E3) return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x1F300 and cp <= 0x1F64F) or (cp >= 0x1F680 and cp <= 0x1F6FF) or
        (cp >= 0x1F900 and cp <= 0x1F9FF) or (cp >= 0x20000 and cp <= 0x3FFFD) or cp == 0x2615 or cp == 0x23F1 or cp == 0x23F8)
        return 2;
    return 1;
}

/// Display width of UTF-8 text.
pub fn textWidth(s: []const u8) usize {
    var w: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| w += cpWidth(cp);
    return w;
}

pub const Screen = struct {
    gpa: Allocator,
    cols: u16 = 0,
    rows: u16 = 0,
    back: []Cell = &.{},
    front: []Cell = &.{},
    /// The front buffer no longer matches the terminal (first frame, resize).
    stale: bool = true,
    out: std.ArrayList(u8) = .empty,
    background: Rgb,

    pub fn init(gpa: Allocator, background: Rgb) Screen {
        return .{ .gpa = gpa, .background = background };
    }

    pub fn deinit(s: *Screen) void {
        s.gpa.free(s.back);
        s.gpa.free(s.front);
        s.out.deinit(s.gpa);
    }

    pub fn resize(s: *Screen, cols: u16, rows: u16) !void {
        if (cols == s.cols and rows == s.rows) return;
        const n = @as(usize, cols) * rows;
        s.gpa.free(s.back);
        s.gpa.free(s.front);
        s.back = try s.gpa.alloc(Cell, n);
        s.front = try s.gpa.alloc(Cell, n);
        s.cols = cols;
        s.rows = rows;
        s.stale = true;
        s.clear();
    }

    pub fn clear(s: *Screen) void {
        @memset(s.back, .{ .fg = s.background, .bg = s.background });
    }

    fn at(s: *Screen, x: i32, y: i32) ?*Cell {
        if (x < 0 or y < 0 or x >= s.cols or y >= s.rows) return null;
        return &s.back[@as(usize, @intCast(y)) * s.cols + @as(usize, @intCast(x))];
    }

    /// Paints the background of a rectangle.
    pub fn fill(s: *Screen, x: i32, y: i32, w: i32, h: i32, bg: Rgb) void {
        var yy = y;
        while (yy < y + h) : (yy += 1) {
            var xx = x;
            while (xx < x + w) : (xx += 1) {
                if (s.at(xx, yy)) |c| c.* = .{ .fg = c.fg, .bg = bg };
            }
        }
    }

    /// Writes one code point; returns the width it took.
    pub fn put(s: *Screen, x: i32, y: i32, cp: u21, style: Style) u2 {
        const w = cpWidth(cp);
        if (w == 0) return 0;
        const cell = s.at(x, y) orelse return w;
        var bytes: [4]u8 = @splat(0);
        const len = std.unicode.utf8Encode(cp, &bytes) catch return w;
        cell.* = .{ .bytes = bytes, .len = @intCast(len), .fg = style.fg, .bg = style.bg orelse cell.bg, .attrs = style.attrs };
        if (w == 2) if (s.at(x + 1, y)) |next| {
            next.* = .{ .bytes = @splat(0), .len = 0, .fg = style.fg, .bg = style.bg orelse next.bg };
        };
        return w;
    }

    /// Writes text from `x`, clipped at `max_x`; returns the x after it.
    pub fn text(s: *Screen, x: i32, y: i32, str: []const u8, max_x: i32, style: Style) i32 {
        var cx = x;
        var it = std.unicode.Utf8View.initUnchecked(str).iterator();
        while (it.nextCodepoint()) |cp| {
            const w: i32 = cpWidth(cp);
            if (cx + w > max_x) break;
            _ = s.put(cx, y, cp, style);
            cx += w;
        }
        return cx;
    }

    fn sgr(s: *Screen, c: Cell) !void {
        var buf: [96]u8 = undefined;
        const a = c.attrs;
        const seq = try std.fmt.bufPrint(&buf, "\x1b[0;{s}{s}{s}{s}{s}38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{
            if (a.bold) "1;" else "",
            if (a.dim) "2;" else "",
            if (a.italic) "3;" else "",
            if (a.underline) "4;" else "",
            if (a.strike) "9;" else "",
            c.fg.r,
            c.fg.g,
            c.fg.b,
            c.bg.r,
            c.bg.g,
            c.bg.b,
        });
        try s.out.appendSlice(s.gpa, seq);
    }

    /// The bytes that bring the terminal from the last frame to this one.
    pub fn diff(s: *Screen) ![]const u8 {
        s.out.clearRetainingCapacity();
        try s.out.appendSlice(s.gpa, "\x1b[?2026h"); // synchronized update: no tearing
        var last: ?Cell = null;
        var cursor: ?usize = null;
        for (s.back, 0..) |c, i| {
            if (!s.stale and c.eql(s.front[i])) continue;
            if (c.len == 0) continue; // the right half of a wide character
            if (cursor != i) {
                var buf: [24]u8 = undefined;
                try s.out.appendSlice(s.gpa, try std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ i / s.cols + 1, i % s.cols + 1 }));
            }
            if (last == null or !last.?.fg.eql(c.fg) or !last.?.bg.eql(c.bg) or @as(u8, @bitCast(last.?.attrs)) != @as(u8, @bitCast(c.attrs))) try s.sgr(c);
            last = c;
            try s.out.appendSlice(s.gpa, c.bytes[0..c.len]);
            const w = std.unicode.utf8Decode(c.bytes[0..c.len]) catch ' ';
            cursor = i + cpWidth(w);
        }
        try s.out.appendSlice(s.gpa, "\x1b[?2026l");
        @memcpy(s.front, s.back);
        s.stale = false;
        return s.out.items;
    }
};

test "only changed cells are written" {
    var s: Screen = .init(std.testing.allocator, .hex(0));
    defer s.deinit();
    try s.resize(10, 2);
    _ = s.text(0, 0, "hello", 10, .{ .fg = .hex(0xffffff) });
    const first = try s.diff();
    try std.testing.expect(std.mem.indexOf(u8, first, "hello") != null);
    _ = s.text(0, 0, "help!", 10, .{ .fg = .hex(0xffffff) });
    const second = try s.diff();
    try std.testing.expect(std.mem.indexOf(u8, second, "hello") == null);
    try std.testing.expect(std.mem.indexOf(u8, second, "p!") != null);
}

test "text width" {
    try std.testing.expectEqual(@as(usize, 5), textWidth("héllo"));
    try std.testing.expectEqual(@as(usize, 2), textWidth("☕"));
}
