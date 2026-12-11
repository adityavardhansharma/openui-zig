//! `Svg(children, viewBox, label?, width?, height?)` and its shapes, drawn on a braille
//! canvas: Circle, Ellipse, Rect, Line, Path (M L H V C S Q T A Z), Polyline, Polygon,
//! SvgText, and G with `translate`, `scale`, and `rotate` transforms.
//!
//! As the spec asks: fill defaults to the text color; a shape with only a stroke stays
//! unfilled; a Path is unfilled unless `fill` is set; invalid path data draws nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const openui = @import("openui");
const ui = @import("openui-ui");
const render = @import("render.zig");
const Canvas = @import("canvas.zig").Canvas;
const Element = openui.value.Element;
const Value = openui.value.Value;
const Rgb = ui.color.Rgb;
const props = ui.props;

/// An affine transform: x' = a·x + c·y + e, y' = b·x + d·y + f.
const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    fn mul(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }

    fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
        return .{ m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f };
    }

    fn scale(m: Matrix) f64 {
        return @sqrt(@abs(m.a * m.d - m.b * m.c));
    }
};

/// `translate(10 0) rotate(30 50 50) scale(2)`; an unreadable transform is identity.
fn parseTransform(s: []const u8) Matrix {
    var m: Matrix = .{};
    var rest = s;
    while (std.mem.indexOfScalar(u8, rest, '(')) |open| {
        const name = std.mem.trim(u8, rest[0..open], " ,\t");
        const close = std.mem.indexOfScalarPos(u8, rest, open, ')') orelse break;
        var nums: [6]f64 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, rest[open + 1 .. close], " ,\t");
        while (it.next()) |tok| {
            if (n == nums.len) break;
            nums[n] = std.fmt.parseFloat(f64, tok) catch return .{};
            n += 1;
        }
        const t: Matrix = if (std.mem.eql(u8, name, "translate") and n >= 1)
            .{ .e = nums[0], .f = if (n > 1) nums[1] else 0 }
        else if (std.mem.eql(u8, name, "scale") and n >= 1)
            .{ .a = nums[0], .d = if (n > 1) nums[1] else nums[0] }
        else if (std.mem.eql(u8, name, "rotate") and n >= 1) blk: {
            const r = nums[0] * std.math.pi / 180;
            const rot: Matrix = .{ .a = @cos(r), .b = @sin(r), .c = -@sin(r), .d = @cos(r) };
            if (n >= 3) {
                const to: Matrix = .{ .e = nums[1], .f = nums[2] };
                const back: Matrix = .{ .e = -nums[1], .f = -nums[2] };
                break :blk to.mul(rot).mul(back);
            }
            break :blk rot;
        } else if (std.mem.eql(u8, name, "matrix") and n == 6)
            .{ .a = nums[0], .b = nums[1], .c = nums[2], .d = nums[3], .e = nums[4], .f = nums[5] }
        else
            return .{};
        m = m.mul(t);
        rest = rest[close + 1 ..];
    }
    return m;
}

const Ctx = struct {
    f: *render.Frame,
    canvas: *Canvas,
    m: Matrix,
    a: Allocator,
    labels: *std.ArrayList(Label),
};

const Label = struct { x: f64, y: f64, text: []const u8, color: Rgb, anchor: []const u8, bold: bool };

fn num(e: *const Element, name: []const u8) f64 {
    return props.numberOr(e, name, 0);
}

fn paint(c: *Ctx, e: *const Element, name: []const u8) ?Rgb {
    const s = props.string(e, name) orelse return null;
    if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "transparent")) return null;
    const rgb = c.f.theme.parse(s) orelse c.f.theme.ink;
    const opacity = std.math.clamp(props.numberOr(e, "opacity", 1), 0, 1);
    return render.ink(c.f, Rgb.mix(c.f.bg, rgb, @floatCast(opacity)));
}

/// Fill: as given, else the text color unless only a stroke is set.
fn fillOf(c: *Ctx, e: *const Element) ?Rgb {
    if (props.string(e, "fill") != null) return paint(c, e, "fill");
    if (props.string(e, "stroke") != null) return null;
    return render.ink(c.f, c.f.theme.ink);
}

fn polyline(c: *Ctx, pts: []const [2]f64, closed: bool, fill: ?Rgb, stroke: ?Rgb) Allocator.Error!void {
    if (pts.len == 0) return;
    if (fill) |rgb| if (pts.len >= 3) {
        const xs = try c.a.alloc(f64, pts.len);
        const ys = try c.a.alloc(f64, pts.len);
        for (pts, xs, ys) |p, *x, *y| {
            const t = c.m.apply(p[0], p[1]);
            x.* = t[0];
            y.* = t[1];
        }
        c.canvas.fillPolygon(xs, ys, rgb);
    };
    const rgb = stroke orelse return;
    var prev = c.m.apply(pts[0][0], pts[0][1]);
    for (pts[1..]) |p| {
        const t = c.m.apply(p[0], p[1]);
        c.canvas.line(prev[0], prev[1], t[0], t[1], rgb);
        prev = t;
    }
    if (closed and pts.len > 2) {
        const first = c.m.apply(pts[0][0], pts[0][1]);
        c.canvas.line(prev[0], prev[1], first[0], first[1], rgb);
    }
}

fn parsePoints(a: Allocator, s: []const u8) Allocator.Error![]const [2]f64 {
    var out: std.ArrayList([2]f64) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " ,\t\n");
    while (it.next()) |xs| {
        const ys = it.next() orelse break;
        const x = std.fmt.parseFloat(f64, xs) catch break;
        const y = std.fmt.parseFloat(f64, ys) catch break;
        try out.append(a, .{ x, y });
    }
    return out.items;
}

fn ellipsePoints(a: Allocator, cx: f64, cy: f64, rx: f64, ry: f64) Allocator.Error![]const [2]f64 {
    const n: usize = 48;
    const pts = try a.alloc([2]f64, n);
    for (pts, 0..) |*p, i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)) * std.math.tau;
        p.* = .{ cx + rx * @cos(t), cy + ry * @sin(t) };
    }
    return pts;
}

// ─── Path data ──────────────────────────────────────────────────────────────

const PathReader = struct {
    s: []const u8,
    i: usize = 0,

    fn skip(r: *PathReader) void {
        while (r.i < r.s.len and (std.ascii.isWhitespace(r.s[r.i]) or r.s[r.i] == ',')) r.i += 1;
    }

    fn command(r: *PathReader) ?u8 {
        r.skip();
        if (r.i < r.s.len and std.ascii.isAlphabetic(r.s[r.i])) {
            r.i += 1;
            return r.s[r.i - 1];
        }
        return null;
    }

    fn hasNumber(r: *PathReader) bool {
        r.skip();
        if (r.i >= r.s.len) return false;
        const ch = r.s[r.i];
        return std.ascii.isDigit(ch) or ch == '-' or ch == '+' or ch == '.';
    }

    fn number(r: *PathReader) ?f64 {
        r.skip();
        const start = r.i;
        if (r.i < r.s.len and (r.s[r.i] == '-' or r.s[r.i] == '+')) r.i += 1;
        var dot = false;
        while (r.i < r.s.len) : (r.i += 1) {
            const ch = r.s[r.i];
            if (std.ascii.isDigit(ch)) continue;
            if (ch == '.' and !dot) {
                dot = true;
                continue;
            }
            if ((ch == 'e' or ch == 'E') and r.i + 1 < r.s.len) {
                r.i += 1;
                if (r.s[r.i] == '-' or r.s[r.i] == '+') r.i += 1;
                while (r.i < r.s.len and std.ascii.isDigit(r.s[r.i])) r.i += 1;
            }
            break;
        }
        return std.fmt.parseFloat(f64, r.s[start..r.i]) catch null;
    }

    /// An arc flag: a single 0 or 1, possibly without a separator.
    fn flag(r: *PathReader) ?bool {
        r.skip();
        if (r.i >= r.s.len) return null;
        const ch = r.s[r.i];
        if (ch != '0' and ch != '1') return null;
        r.i += 1;
        return ch == '1';
    }
};

const Subpath = struct { pts: std.ArrayList([2]f64) = .empty, closed: bool = false };

/// Flattens path data to polylines. Returns null for invalid data (nothing draws).
fn flattenPath(a: Allocator, d: []const u8) Allocator.Error!?[]Subpath {
    var subs: std.ArrayList(Subpath) = .empty;
    var r: PathReader = .{ .s = d };
    var cur: [2]f64 = .{ 0, 0 };
    var start: [2]f64 = .{ 0, 0 };
    var last_ctrl: ?[2]f64 = null;
    var last_cmd: u8 = 0;
    var cmd: u8 = r.command() orelse return null;
    if (cmd != 'M' and cmd != 'm') return null;
    const segments = 14;
    while (true) {
        const rel = std.ascii.isLower(cmd);
        const base: [2]f64 = if (rel) cur else .{ 0, 0 };
        const up = std.ascii.toUpper(cmd);
        switch (up) {
            'M' => {
                const x = r.number() orelse return null;
                const y = r.number() orelse return null;
                cur = .{ base[0] + x, base[1] + y };
                start = cur;
                try subs.append(a, .{});
                try subs.items[subs.items.len - 1].pts.append(a, cur);
                cmd = if (rel) 'l' else 'L'; // further pairs are line-tos
            },
            'L', 'H', 'V' => {
                var x = cur[0];
                var y = cur[1];
                if (up == 'L') {
                    x = base[0] + (r.number() orelse return null);
                    y = base[1] + (r.number() orelse return null);
                } else if (up == 'H') {
                    x = (if (rel) cur[0] else 0) + (r.number() orelse return null);
                } else {
                    y = (if (rel) cur[1] else 0) + (r.number() orelse return null);
                }
                cur = .{ x, y };
            },
            'C', 'S', 'Q', 'T' => {
                var c1: [2]f64 = cur;
                var c2: [2]f64 = undefined;
                var end: [2]f64 = undefined;
                const reflect = struct {
                    fn of(p: [2]f64, about: [2]f64) [2]f64 {
                        return .{ 2 * about[0] - p[0], 2 * about[1] - p[1] };
                    }
                }.of;
                const smooth_prev = std.ascii.toUpper(last_cmd);
                switch (up) {
                    'C' => {
                        c1 = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                        c2 = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                    },
                    'S' => {
                        c1 = if (last_ctrl != null and (smooth_prev == 'C' or smooth_prev == 'S')) reflect(last_ctrl.?, cur) else cur;
                        c2 = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                    },
                    'Q' => {
                        c1 = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                        c2 = c1;
                    },
                    else => {
                        c1 = if (last_ctrl != null and (smooth_prev == 'Q' or smooth_prev == 'T')) reflect(last_ctrl.?, cur) else cur;
                        c2 = c1;
                    },
                }
                end = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                const pts = &subs.items[subs.items.len - 1].pts;
                for (1..segments + 1) |k| {
                    const t = @as(f64, @floatFromInt(k)) / segments;
                    const mt = 1 - t;
                    const p: [2]f64 = if (up == 'C' or up == 'S') .{
                        mt * mt * mt * cur[0] + 3 * mt * mt * t * c1[0] + 3 * mt * t * t * c2[0] + t * t * t * end[0],
                        mt * mt * mt * cur[1] + 3 * mt * mt * t * c1[1] + 3 * mt * t * t * c2[1] + t * t * t * end[1],
                    } else .{
                        mt * mt * cur[0] + 2 * mt * t * c1[0] + t * t * end[0],
                        mt * mt * cur[1] + 2 * mt * t * c1[1] + t * t * end[1],
                    };
                    try pts.append(a, p);
                }
                last_ctrl = c2;
                cur = end;
                last_cmd = cmd;
                if (!r.hasNumber()) {
                    cmd = r.command() orelse break;
                }
                continue;
            },
            'A' => {
                const rx0 = @abs(r.number() orelse return null);
                const ry0 = @abs(r.number() orelse return null);
                const rot = (r.number() orelse return null) * std.math.pi / 180;
                const large = r.flag() orelse return null;
                const sweep = r.flag() orelse return null;
                const end: [2]f64 = .{ base[0] + (r.number() orelse return null), base[1] + (r.number() orelse return null) };
                try arcTo(a, &subs.items[subs.items.len - 1].pts, cur, end, rx0, ry0, rot, large, sweep);
                cur = end;
            },
            'Z' => {
                subs.items[subs.items.len - 1].closed = true;
                cur = start;
                last_cmd = cmd;
                last_ctrl = null;
                cmd = r.command() orelse break;
                if (std.ascii.toUpper(cmd) != 'M') {
                    try subs.append(a, .{});
                    try subs.items[subs.items.len - 1].pts.append(a, cur);
                }
                continue;
            },
            else => return null,
        }
        if (up != 'M') try subs.items[subs.items.len - 1].pts.append(a, cur);
        last_cmd = cmd;
        last_ctrl = null;
        if (r.hasNumber()) continue;
        cmd = r.command() orelse break;
    }
    return subs.items;
}

/// An elliptical arc by the SVG endpoint-to-center conversion (SVG 1.1, F.6.5).
fn arcTo(a: Allocator, pts: *std.ArrayList([2]f64), p0: [2]f64, p1: [2]f64, rx_in: f64, ry_in: f64, phi: f64, large: bool, sweep: bool) Allocator.Error!void {
    var rx = rx_in;
    var ry = ry_in;
    if (rx == 0 or ry == 0) return pts.append(a, p1);
    const cphi = @cos(phi);
    const sphi = @sin(phi);
    const dx = (p0[0] - p1[0]) / 2;
    const dy = (p0[1] - p1[1]) / 2;
    const x1 = cphi * dx + sphi * dy;
    const y1 = -sphi * dx + cphi * dy;
    const lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
    if (lambda > 1) {
        rx *= @sqrt(lambda);
        ry *= @sqrt(lambda);
    }
    const num_ = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
    const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    var coef = if (den == 0) 0 else @sqrt(@max(0, num_ / den));
    if (large == sweep) coef = -coef;
    const cx1 = coef * rx * y1 / ry;
    const cy1 = -coef * ry * x1 / rx;
    const cx = cphi * cx1 - sphi * cy1 + (p0[0] + p1[0]) / 2;
    const cy = sphi * cx1 + cphi * cy1 + (p0[1] + p1[1]) / 2;
    const angle = struct {
        fn f(ux: f64, uy: f64, vx: f64, vy: f64) f64 {
            return std.math.atan2(ux * vy - uy * vx, ux * vx + uy * vy);
        }
    }.f;
    const t1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry);
    var dt = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry);
    if (!sweep and dt > 0) dt -= std.math.tau;
    if (sweep and dt < 0) dt += std.math.tau;
    const n: usize = @intFromFloat(@max(4, @ceil(@abs(dt) / (std.math.pi / 12.0))));
    for (1..n + 1) |k| {
        const t = t1 + dt * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
        try pts.append(a, .{ cx + rx * @cos(t) * cphi - ry * @sin(t) * sphi, cy + rx * @cos(t) * sphi + ry * @sin(t) * cphi });
    }
}

// ─── Shapes ─────────────────────────────────────────────────────────────────

fn shape(c: *Ctx, v: Value) Allocator.Error!void {
    const e = switch (v) {
        .element => |el| el,
        else => return,
    };
    const T = enum { Circle, Ellipse, Rect, Line, Path, Polyline, Polygon, SvgText, G };
    const t = std.meta.stringToEnum(T, e.type_name) orelse return;
    switch (t) {
        .Circle, .Ellipse => {
            const rx = if (t == .Circle) num(e, "r") else num(e, "rx");
            const ry = if (t == .Circle) num(e, "r") else num(e, "ry");
            try polyline(c, try ellipsePoints(c.a, num(e, "cx"), num(e, "cy"), rx, ry), true, fillOf(c, e), paint(c, e, "stroke"));
        },
        .Rect => {
            const x = num(e, "x");
            const y = num(e, "y");
            const w = num(e, "width");
            const h = num(e, "height");
            const pts = [_][2]f64{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } };
            try polyline(c, &pts, true, fillOf(c, e), paint(c, e, "stroke"));
        },
        .Line => {
            const pts = [_][2]f64{ .{ num(e, "x1"), num(e, "y1") }, .{ num(e, "x2"), num(e, "y2") } };
            try polyline(c, &pts, false, null, paint(c, e, "stroke") orelse render.ink(c.f, c.f.theme.ink));
        },
        .Polyline, .Polygon => {
            const pts = try parsePoints(c.a, props.stringOr(e, "points", ""));
            const closed = t == .Polygon;
            const fill = if (closed) fillOf(c, e) else paint(c, e, "fill");
            const stroke = paint(c, e, "stroke") orelse (if (!closed) render.ink(c.f, c.f.theme.ink) else null);
            try polyline(c, pts, closed, fill, stroke);
        },
        .Path => {
            const subs = (try flattenPath(c.a, props.stringOr(e, "d", ""))) orelse return;
            const fill = paint(c, e, "fill");
            const stroke = paint(c, e, "stroke") orelse (if (fill == null) render.ink(c.f, c.f.theme.ink) else null);
            for (subs) |sp| try polyline(c, sp.pts.items, sp.closed, fill, stroke);
        },
        .SvgText => {
            const p = c.m.apply(num(e, "x"), num(e, "y"));
            try c.labels.append(c.a, .{
                .x = p[0],
                .y = p[1],
                .text = props.stringOr(e, "text", ""),
                .color = paint(c, e, "fill") orelse render.ink(c.f, c.f.theme.ink),
                .anchor = props.stringOr(e, "anchor", "start"),
                .bold = !std.mem.eql(u8, props.stringOr(e, "weight", "normal"), "normal"),
            });
        },
        .G => {
            var inner = c.*;
            inner.m = c.m.mul(parseTransform(props.stringOr(e, "transform", "")));
            for (props.list(e, "children")) |child| try shape(&inner, child);
        },
    }
}

/// Draws an Svg element; returns its height in rows.
pub fn draw(f: *render.Frame, e: *Element, r: render.Rect) Allocator.Error!i32 {
    var vb: [4]f64 = .{ 0, 0, 100, 100 };
    var it = std.mem.tokenizeAny(u8, props.stringOr(e, "viewBox", ""), " ,");
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n == 4) break;
        vb[n] = std.fmt.parseFloat(f64, tok) catch break;
    }
    if (vb[2] <= 0 or vb[3] <= 0) return 0;
    // Width: a pixel length (8 px per column) or the full width.
    var cols = r.w;
    if (props.number(e, "width")) |px| cols = std.math.clamp(render.colsOf(px), 8, r.w);
    // Dots are near square (2 per column, 4 per row), so the aspect ratio holds.
    const scale = @as(f64, @floatFromInt(cols * 2)) / vb[2];
    const rows: i32 = std.math.clamp(@as(i32, @intFromFloat(@ceil(vb[3] * scale / 4))), 2, 32);
    var canvas = try Canvas.init(f.a, @intCast(cols), @intCast(rows));
    var labels: std.ArrayList(Label) = .empty;
    var c: Ctx = .{ .f = f, .canvas = &canvas, .m = .{ .a = scale, .d = scale, .e = -vb[0] * scale, .f = -vb[1] * scale }, .a = f.a, .labels = &labels };
    for (props.list(e, "children")) |child| try shape(&c, child);
    for (0..@intCast(rows)) |ry| {
        const doc_y = r.y + @as(i32, @intCast(ry));
        if (!render.visible(f, doc_y)) continue;
        var sub = canvas;
        sub.dots = canvas.dots[ry * 4 * canvas.width .. (ry + 1) * 4 * canvas.width];
        sub.height = 4;
        sub.blit(f.screen, r.x, doc_y + f.origin, null);
    }
    // Text labels over the drawing, at their cell.
    for (labels.items) |l| {
        const w: i32 = @intCast(@import("screen.zig").textWidth(l.text));
        var lx = r.x + @as(i32, @intFromFloat(@round(l.x / 2)));
        if (std.mem.eql(u8, l.anchor, "middle")) lx -= @divTrunc(w, 2) else if (std.mem.eql(u8, l.anchor, "end")) lx -= w;
        const ly = r.y + @as(i32, @intFromFloat(@floor(l.y / 4)));
        _ = render.text(f, lx, ly, l.text, r.x + r.w, .{ .fg = l.color, .attrs = .{ .bold = l.bold } });
    }
    var h = rows;
    if (props.string(e, "label")) |label| {
        _ = render.text(f, r.x, r.y + h, label, r.x + r.w, render.style(f, f.theme.muted, .{ .italic = true }));
        h += 1;
    }
    return h;
}

test "path data flattens, invalid data draws nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const subs = (try flattenPath(a, "M10 10 L20 10 h5 v5 C 0 0 0 0 10 10 Q 5 5 0 0 A 5 5 0 0 1 10 0 Z")).?;
    try std.testing.expectEqual(@as(usize, 1), subs.len);
    try std.testing.expect(subs[0].closed);
    try std.testing.expect(subs[0].pts.items.len > 20);
    try std.testing.expect((try flattenPath(a, "hello")) == null);
    const m = parseTransform("translate(10 0) rotate(90)");
    const p = m.apply(1, 0);
    try std.testing.expectApproxEqAbs(@as(f64, 10), p[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), p[1], 1e-9);
}
