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
const geometry = ui.geometry;
const Matrix = geometry.Matrix;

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
            try polyline(c, try geometry.ellipsePoints(c.a, num(e, "cx"), num(e, "cy"), rx, ry), true, fillOf(c, e), paint(c, e, "stroke"));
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
            const pts = try geometry.parsePoints(c.a, props.stringOr(e, "points", ""));
            const closed = t == .Polygon;
            const fill = if (closed) fillOf(c, e) else paint(c, e, "fill");
            const stroke = paint(c, e, "stroke") orelse (if (!closed) render.ink(c.f, c.f.theme.ink) else null);
            try polyline(c, pts, closed, fill, stroke);
        },
        .Path => {
            const subs = (try geometry.flattenPath(c.a, props.stringOr(e, "d", ""))) orelse return;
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
            inner.m = c.m.mul(geometry.parseTransform(props.stringOr(e, "transform", "")));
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
