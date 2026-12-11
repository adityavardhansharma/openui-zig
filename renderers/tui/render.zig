//! Draws an evaluated OpenUI tree (the Intelligent UI library) into the terminal.
//!
//! Layout is one pass: every draw function takes a rectangle (x, y in document rows,
//! width in columns), draws, and returns the height it used. Containers stack, split,
//! or wrap their children; a container's background is tinted afterwards onto the cells
//! that still show its parent's background, so nested backgrounds compose without
//! measuring twice.
//!
//! Interactive components register a `Focusable` while drawing; the viewer routes keys
//! to the focused one. Everything is keyed by stable element keys, so focus, cursors,
//! open popovers, and animations survive re-parses while a response streams.

const std = @import("std");
const Allocator = std.mem.Allocator;
const openui = @import("openui");
const ui = @import("openui-ui");
const Screen = @import("screen.zig").Screen;
const Style = @import("screen.zig").Style;
const Attrs = @import("screen.zig").Attrs;
const textWidth = @import("screen.zig").textWidth;
const Canvas = @import("canvas.zig").Canvas;
const svg = @import("svg.zig");
const bigfont = @import("bigfont.zig");

const Value = openui.value.Value;
const Element = openui.value.Element;
const Rgb = ui.color.Rgb;
const Theme = ui.color.Theme;
const props = ui.props;

pub const FocusKind = enum { button, link, input, textarea, select, segmented, slider, checkbox, radio, popover, flashcard, timer, pressable, carousel };

/// A component that takes keyboard focus, registered while drawing.
pub const Focusable = struct {
    key: []const u8,
    kind: FocusKind,
    element: *Element,
    /// The document rows it occupies.
    top: i32,
    bottom: i32,
    /// The enclosing Form's key, if any.
    form: ?[]const u8,
};

/// Per-widget state that lives across frames.
pub const WidgetState = struct {
    open: bool = false,
    flipped: bool = false,
    cursor: usize = 0,
    highlighted: usize = 0,
    running: bool = false,
    scroll: usize = 0,
};

pub const Frame = struct {
    a: Allocator,
    screen: *Screen,
    theme: *const Theme,
    motion: *ui.anim.Motion,
    rt: *openui.runtime.Runtime,
    widgets: *std.StringHashMapUnmanaged(WidgetState),
    gpa: Allocator,
    focusables: std.ArrayList(Focusable) = .empty,
    focused: ?[]const u8,
    /// Screen row of document row 0.
    origin: i32,
    /// The viewport's document rows; drawing outside is skipped.
    view_top: i32,
    view_bottom: i32,
    /// Forms whose submit was attempted: their field errors show.
    submitted: *const std.StringHashMapUnmanaged(void),
    /// Celebrations whose condition is true this frame.
    celebrations: std.ArrayList([]const u8) = .empty,
    /// Whether any widget wants another frame soon (a running timer, a caret).
    animating: bool = false,
    time: f64,

    // Drawing context, saved and restored around containers.
    bg: Rgb,
    fade: f32 = 1,
    form: ?[]const u8 = null,
};

pub const Rect = struct { x: i32, y: i32, w: i32 };

// ─── Primitives ─────────────────────────────────────────────────────────────

pub fn ink(f: *const Frame, rgb: Rgb) Rgb {
    return if (f.fade >= 1) rgb else Rgb.mix(f.bg, rgb, f.fade);
}

pub fn style(f: *const Frame, fg: Rgb, attrs: Attrs) Style {
    return .{ .fg = ink(f, fg), .attrs = attrs };
}

pub fn visible(f: *const Frame, y: i32) bool {
    return y >= f.view_top and y < f.view_bottom;
}

pub fn put(f: *Frame, x: i32, y: i32, cp: u21, st: Style) void {
    if (!visible(f, y)) return;
    _ = f.screen.put(x, y + f.origin, cp, st);
}

pub fn text(f: *Frame, x: i32, y: i32, s: []const u8, max_x: i32, st: Style) i32 {
    if (!visible(f, y)) return x + @as(i32, @intCast(@min(textWidth(s), @as(usize, @intCast(@max(0, max_x - x))))));
    return f.screen.text(x, y + f.origin, s, max_x, st);
}

fn fillRect(f: *Frame, x: i32, y: i32, w: i32, h: i32, bg: Rgb) void {
    var yy = y;
    while (yy < y + h) : (yy += 1) if (visible(f, yy)) f.screen.fill(x, yy + f.origin, w, 1, bg);
}

/// Tints cells in a rectangle that still show `from` as their background.
fn tint(f: *Frame, x: i32, y: i32, w: i32, h: i32, from: Rgb, to: Rgb) void {
    var yy = y;
    while (yy < y + h) : (yy += 1) {
        if (!visible(f, yy)) continue;
        const sy = yy + f.origin;
        if (sy < 0 or sy >= f.screen.rows) continue;
        var xx = @max(0, x);
        while (xx < @min(x + w, f.screen.cols)) : (xx += 1) {
            const c = &f.screen.back[@as(usize, @intCast(sy)) * f.screen.cols + @as(usize, @intCast(xx))];
            if (c.bg.eql(from)) c.bg = to;
        }
    }
}

fn hline(f: *Frame, x: i32, y: i32, w: i32, cp: u21, fg: Rgb) void {
    var i: i32 = 0;
    while (i < w) : (i += 1) put(f, x + i, y, cp, style(f, fg, .{}));
}

/// A rounded box outline.
fn box(f: *Frame, x: i32, y: i32, w: i32, h: i32, fg: Rgb) void {
    if (w < 2 or h < 2) return;
    const st = style(f, fg, .{});
    put(f, x, y, '╭', st);
    put(f, x + w - 1, y, '╮', st);
    put(f, x, y + h - 1, '╰', st);
    put(f, x + w - 1, y + h - 1, '╯', st);
    hline(f, x + 1, y, w - 2, '─', fg);
    hline(f, x + 1, y + h - 1, w - 2, '─', fg);
    var yy = y + 1;
    while (yy < y + h - 1) : (yy += 1) {
        put(f, x, yy, '│', st);
        put(f, x + w - 1, yy, '│', st);
    }
}

/// Pixel lengths in the spec become terminal cells: ~8 px per column, ~16 px per row.
pub fn colsOf(px: f64) i32 {
    return @intFromFloat(@round(@max(0, px) / 8));
}
pub fn rowsOf(px: f64) i32 {
    return @intFromFloat(@round(@max(0, px) / 16));
}

pub fn colorProp(f: *const Frame, e: *const Element, name: []const u8, default: Rgb) Rgb {
    const s = props.string(e, name) orelse return default;
    return f.theme.parse(s) orelse default;
}

fn accentOf(f: *const Frame, name: []const u8) Rgb {
    return f.theme.token(name) orelse f.theme.primary;
}

// ─── Text ───────────────────────────────────────────────────────────────────

const Run = struct {
    text: []const u8,
    st: Style,
    /// Badges and buttons keep their words together.
    atomic: bool = false,
    bg: ?Rgb = null,
};

/// Wraps styled runs into `r.w` columns; returns the height. `max_lines` truncates with
/// an ellipsis.
fn drawRuns(f: *Frame, runs: []const Run, r: Rect, max_lines: ?usize) i32 {
    var x = r.x;
    var y = r.y;
    const right = r.x + @max(r.w, 1);
    var lines: usize = 1;
    for (runs) |run| {
        var rest = run.text;
        while (rest.len > 0) {
            // A newline breaks the line.
            if (rest[0] == '\n') {
                rest = rest[1..];
                if (max_lines) |m| if (lines >= m) return y - r.y + 1;
                x = r.x;
                y += 1;
                lines += 1;
                continue;
            }
            // The next word, with the spaces before it.
            var end: usize = 0;
            while (end < rest.len and rest[end] == ' ') end += 1;
            while (end < rest.len and rest[end] != ' ' and rest[end] != '\n') end += 1;
            if (run.atomic) end = rest.len;
            const word = rest[0..end];
            const ww: i32 = @intCast(textWidth(word));
            if (x + ww > right and x > r.x) {
                if (max_lines) |m| if (lines >= m) {
                    _ = text(f, @max(r.x, right - 1), y, "…", right + 1, run.st);
                    return y - r.y + 1;
                };
                x = r.x;
                y += 1;
                lines += 1;
                const trimmed = std.mem.trimStart(u8, word, " ");
                rest = rest[end - trimmed.len ..];
                continue;
            }
            var st = run.st;
            if (run.bg) |b| st.bg = ink(f, b);
            x = text(f, x, y, word, right, st);
            rest = rest[end..];
        }
    }
    return y - r.y + 1;
}

/// Inline Markdown in `s` as runs with base style `base`.
fn markdownRuns(f: *Frame, list: *std.ArrayList(Run), s: []const u8, base: Style) Allocator.Error!void {
    for (try ui.markdown.spans(f.a, s)) |span| {
        var st = base;
        if (span.style.bold) st.attrs.bold = true;
        if (span.style.italic) st.attrs.italic = true;
        if (span.style.strike) st.attrs.strike = true;
        if (span.style.link) {
            st.attrs.underline = true;
            st.fg = ink(f, f.theme.info);
        }
        if (span.style.code) {
            st.fg = ink(f, f.theme.warning);
            try list.append(f.a, .{ .text = span.text, .st = st, .bg = f.theme.surface_soft });
            continue;
        }
        try list.append(f.a, .{ .text = span.text, .st = st });
    }
}

/// `Text` content: a string with Markdown, or a list mixing strings and inline
/// components (Icon, Badge, Link, Text).
fn contentRuns(f: *Frame, v: Value, base: Style) Allocator.Error![]const Run {
    var list: std.ArrayList(Run) = .empty;
    switch (v) {
        .string => |s| try markdownRuns(f, &list, s, base),
        .array => |items| for (items) |item| switch (item) {
            .string => |s| try markdownRuns(f, &list, s, base),
            .element => |e| try inlineRuns(f, &list, e, base),
            .number, .boolean => try list.append(f.a, .{ .text = props.display(item, f.a), .st = base }),
            else => {},
        },
        .number, .boolean => try list.append(f.a, .{ .text = props.display(v, f.a), .st = base }),
        else => {},
    }
    return list.items;
}

fn inlineRuns(f: *Frame, list: *std.ArrayList(Run), e: *Element, base: Style) Allocator.Error!void {
    const t = e.type_name;
    if (std.mem.eql(u8, t, "Icon")) {
        try list.append(f.a, .{ .text = ui.icons.glyph(props.stringOr(e, "name", "")), .st = style(f, colorProp(f, e, "color", base.fg), .{}), .atomic = true });
    } else if (std.mem.eql(u8, t, "Badge")) {
        const accent = accentOf(f, props.stringOr(e, "color", "neutral"));
        try list.append(f.a, .{ .text = try std.fmt.allocPrint(f.a, " {s} ", .{props.stringOr(e, "text", "")}), .st = style(f, accent, .{}), .atomic = true, .bg = Rgb.mix(f.bg, accent, 0.2) });
    } else if (std.mem.eql(u8, t, "Link")) {
        try list.append(f.a, .{ .text = props.stringOr(e, "text", ""), .st = style(f, f.theme.info, .{ .underline = true }) });
    } else if (std.mem.eql(u8, t, "Math")) {
        try list.append(f.a, .{ .text = try mathText(f.a, props.stringOr(e, "tex", "")), .st = style(f, base.fg, .{ .italic = true }) });
    } else {
        try list.appendSlice(f.a, try contentRuns(f, props.get(e, "text"), base));
    }
}

/// TeX as readable Unicode: `\frac{a}{b}` as a/b, Greek letters, superscripts.
fn mathText(a: Allocator, tex: []const u8) Allocator.Error![]const u8 {
    const subs = [_]struct { []const u8, []const u8 }{
        .{ "\\alpha", "α" },
        .{ "\\beta", "β" },
        .{ "\\gamma", "γ" },
        .{ "\\delta", "δ" },
        .{ "\\Delta", "Δ" },
        .{ "\\pi", "π" },
        .{ "\\theta", "θ" },
        .{ "\\lambda", "λ" },
        .{ "\\mu", "μ" },
        .{ "\\sigma", "σ" },
        .{ "\\Sigma", "Σ" },
        .{ "\\sum", "Σ" },
        .{ "\\int", "∫" },
        .{ "\\infty", "∞" },
        .{ "\\cdot", "·" },
        .{ "\\times", "×" },
        .{ "\\div", "÷" },
        .{ "\\pm", "±" },
        .{ "\\leq", "≤" },
        .{ "\\geq", "≥" },
        .{ "\\neq", "≠" },
        .{ "\\approx", "≈" },
        .{ "\\sqrt", "√" },
        .{ "\\to", "→" },
        .{ "\\rightarrow", "→" },
        .{ "\\partial", "∂" },
        .{ "\\nabla", "∇" },
        .{ "\\omega", "ω" },
        .{ "\\phi", "φ" },
        .{ "\\epsilon", "ε" },
        .{ "^2", "²" },
        .{ "^3", "³" },
        .{ "^n", "ⁿ" },
        .{ "_0", "₀" },
        .{ "_1", "₁" },
        .{ "_2", "₂" },
        .{ "\\left", "" },
        .{ "\\right", "" },
        .{ "\\,", " " },
        .{ "\\ ", " " },
    };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < tex.len) {
        if (std.mem.startsWith(u8, tex[i..], "\\frac{")) {
            const num_end = std.mem.indexOfScalarPos(u8, tex, i + 6, '}') orelse tex.len;
            const den_start = num_end + 2;
            const den_end = if (den_start <= tex.len) std.mem.indexOfScalarPos(u8, tex, den_start, '}') orelse tex.len else tex.len;
            try out.appendSlice(a, try mathText(a, tex[i + 6 .. num_end]));
            try out.append(a, '/');
            if (den_start <= tex.len) try out.appendSlice(a, try mathText(a, tex[den_start..den_end]));
            i = @min(den_end + 1, tex.len);
            continue;
        }
        for (subs) |s| if (std.mem.startsWith(u8, tex[i..], s[0])) {
            try out.appendSlice(a, s[1]);
            i += s[0].len;
            continue :outer;
        };
        if (tex[i] != '{' and tex[i] != '}') try out.append(a, tex[i]);
        i += 1;
    }
    return out.items;
}

// ─── Dispatch ───────────────────────────────────────────────────────────────

/// Draws a value at `r`; returns its height in rows.
pub fn drawValue(f: *Frame, v: Value, r: Rect, key: []const u8, index: usize) Allocator.Error!i32 {
    switch (v) {
        .element => |e| return drawElement(f, e, r, key, index),
        .string => |s| return drawRuns(f, try contentRuns(f, .{ .string = s }, style(f, f.theme.ink, .{})), r, null),
        .number, .boolean => return drawRuns(f, &.{.{ .text = props.display(v, f.a), .st = style(f, f.theme.ink, .{}) }}, r, null),
        else => return 0,
    }
}

pub fn drawElement(f: *Frame, e: *Element, r: Rect, parent_key: []const u8, index: usize) Allocator.Error!i32 {
    var kbuf: [256]u8 = undefined;
    const key = try f.a.dupe(u8, props.key(&kbuf, parent_key, e, index));

    // New components fade in.
    const saved_fade = f.fade;
    defer f.fade = saved_fade;
    f.fade = @min(f.fade, @as(f32, @floatCast(f.motion.appear(key, 0.28))));

    const T = enum { Col, Row, Box, Grid, Card, Carousel, Popover, Divider, Spacer, Title, Text, Caption, Label, Badge, Link, List, ListItem, Markdown, Quote, Code, Math, Button, IconButton, Pressable, Input, TextArea, Select, SegmentedControl, Slider, Checkbox, RadioGroup, DatePicker, Timer, Form, Image, Icon, Table, Chart, Flashcard, Celebration, Svg };
    const t = std.meta.stringToEnum(T, e.type_name) orelse {
        // An unknown container still shows its children.
        if (props.get(e, "children") == .array) return stack(f, e, r, key, 1);
        return 0;
    };
    return switch (t) {
        .Col => stack(f, e, r, key, rowsOf(props.numberOr(e, "gap", 16))),
        .Row => row(f, e, r, key),
        .Box => boxEl(f, e, r, key),
        .Grid => grid(f, e, r, key),
        .Card => card(f, e, r, key),
        .Carousel => carousel(f, e, r, key),
        .Popover => popover(f, e, r, key),
        .Divider => blk: {
            hline(f, r.x, r.y, r.w, '─', f.theme.border);
            break :blk 1;
        },
        .Spacer => 0,
        .Title => title(f, e, r),
        .Text => textEl(f, e, r),
        .Caption => drawRuns(f, try contentRuns(f, props.get(e, "text"), style(f, colorProp(f, e, "color", f.theme.muted), .{})), r, null),
        .Label => drawRuns(f, try contentRuns(f, props.get(e, "text"), style(f, f.theme.secondary, .{ .bold = true })), r, null),
        .Badge, .Icon, .Link, .Math => blk: {
            var list: std.ArrayList(Run) = .empty;
            try inlineRuns(f, &list, e, style(f, f.theme.ink, .{}));
            if (t == .Link) try f.focusables.append(f.a, .{ .key = key, .kind = .link, .element = e, .top = r.y, .bottom = r.y + 1, .form = f.form });
            if (t == .Link and isFocused(f, key)) list.items[0].st.attrs.bold = true;
            break :blk drawRuns(f, list.items, r, null);
        },
        .List => listEl(f, e, r, key),
        .ListItem => listItem(f, e, r, key, "•", 0),
        .Markdown => markdownEl(f, e, r),
        .Quote => quote(f, e, r),
        .Code => code(f, e, r),
        .Button => button(f, e, r, key, .button),
        .IconButton => button(f, e, r, key, .button),
        .Pressable => pressable(f, e, r, key),
        .Input, .DatePicker => input(f, e, r, key, 1),
        .TextArea => input(f, e, r, key, @intFromFloat(std.math.clamp(props.numberOr(e, "rows", 3), 2, 20))),
        .Select => select(f, e, r, key),
        .SegmentedControl => segmented(f, e, r, key),
        .Slider => slider(f, e, r, key),
        .Checkbox => checkbox(f, e, r, key),
        .RadioGroup => radio(f, e, r, key),
        .Timer => timer(f, e, r, key),
        .Form => form(f, e, r, key),
        .Image => image(f, e, r),
        .Table => table(f, e, r, key),
        .Chart => chart(f, e, r, key),
        .Flashcard => flashcard(f, e, r, key),
        .Celebration => blk: {
            if (props.boolean(e, "when")) try f.celebrations.append(f.a, key);
            break :blk 0;
        },
        .Svg => svg.draw(f, e, r),
    };
}

fn isFocused(f: *const Frame, key: []const u8) bool {
    const k = f.focused orelse return false;
    return std.mem.eql(u8, k, key);
}

fn widget(f: *Frame, key: []const u8) *WidgetState {
    const gop = f.widgets.getOrPut(f.gpa, key) catch return &scratch_state;
    if (!gop.found_existing) {
        gop.key_ptr.* = f.gpa.dupe(u8, key) catch {
            _ = f.widgets.remove(key);
            return &scratch_state;
        };
        gop.value_ptr.* = .{};
    }
    return gop.value_ptr;
}

var scratch_state: WidgetState = .{};

// ─── Layout containers ──────────────────────────────────────────────────────

fn stack(f: *Frame, e: *Element, r: Rect, key: []const u8, gap: i32) Allocator.Error!i32 {
    var y = r.y;
    var first = true;
    for (props.list(e, "children"), 0..) |child, i| {
        if (child == .null) continue;
        if (child == .element and std.mem.eql(u8, child.element.type_name, "Spacer")) continue;
        if (!first) y += gap;
        const h = try drawValue(f, child, .{ .x = r.x, .y = y, .w = r.w }, key, i);
        if (h == 0) {
            if (!first) y -= gap;
            continue;
        }
        first = false;
        y += h;
    }
    return y - r.y;
}

/// The width a component wants in a row, when it has a natural one.
fn naturalWidth(f: *Frame, v: Value) ?i32 {
    const e = switch (v) {
        .element => |el| el,
        .string => |s| return @intCast(textWidth(s)),
        else => return null,
    };
    const t = e.type_name;
    const w = struct {
        fn of(s: []const u8) i32 {
            return @intCast(textWidth(s));
        }
    }.of;
    if (std.mem.eql(u8, t, "Badge")) return w(props.stringOr(e, "text", "")) + 2;
    if (std.mem.eql(u8, t, "Button")) {
        const icon: i32 = if (props.string(e, "icon") != null) 2 else 0;
        return w(props.stringOr(e, "label", "")) + 4 + icon;
    }
    if (std.mem.eql(u8, t, "IconButton")) return 3;
    if (std.mem.eql(u8, t, "Icon")) return 2;
    if (std.mem.eql(u8, t, "Link")) return w(props.stringOr(e, "text", ""));
    if (std.mem.eql(u8, t, "Caption") or std.mem.eql(u8, t, "Label")) {
        const s = props.string(e, "text") orelse return null;
        return w(s);
    }
    if (std.mem.eql(u8, t, "Title")) {
        const s = props.string(e, "text") orelse return null;
        const size = props.stringOr(e, "size", "md");
        if (bigfont.wants(size) and bigfont.canRender(s)) return @intCast(bigfont.width(s));
        return w(s);
    }
    if (std.mem.eql(u8, t, "Text")) {
        const s = props.string(e, "text") orelse return null;
        if (textWidth(s) <= 24) return w(s);
        return null;
    }
    if (std.mem.eql(u8, t, "Checkbox")) return w(props.stringOr(e, "label", "")) + 4;
    _ = f;
    return null;
}

fn isSpacer(v: Value) bool {
    return v == .element and std.mem.eql(u8, v.element.type_name, "Spacer");
}

fn row(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const items = props.list(e, "children");
    const gap = colsOf(props.numberOr(e, "gap", 16));
    const justify = props.stringOr(e, "justify", "start");
    const wrap = props.boolean(e, "wrap");

    // Widths: natural ones as they are, the rest share what is left.
    const widths = try f.a.alloc(i32, items.len);
    var fixed: i32 = 0;
    var flex: i32 = 0;
    var spacers: i32 = 0;
    var count: i32 = 0;
    for (items, widths) |item, *w| {
        w.* = 0;
        if (item == .null) continue;
        if (isSpacer(item)) {
            spacers += 1;
            continue;
        }
        count += 1;
        if (naturalWidth(f, item)) |n| {
            w.* = @min(n, r.w);
            fixed += w.*;
        } else {
            w.* = -1;
            flex += 1;
        }
    }
    const gaps = gap * @max(0, count - 1);
    var left = r.w - fixed - gaps;
    if (flex > 0) {
        const share = @max(6, @divTrunc(left, flex));
        for (widths) |*w| if (w.* == -1) {
            w.* = share;
        };
        left = 0;
    }

    var x = r.x;
    var y = r.y;
    var line_h: i32 = 0;
    var height: i32 = 0;
    if (spacers == 0 and left > 0) {
        if (std.mem.eql(u8, justify, "end")) x += left;
        if (std.mem.eql(u8, justify, "center")) x += @divTrunc(left, 2);
    }
    const between_extra: i32 = if (spacers == 0 and std.mem.eql(u8, justify, "between") and count > 1) @divTrunc(left, count - 1) else 0;
    for (items, widths, 0..) |item, w, i| {
        if (item == .null) continue;
        if (isSpacer(item)) {
            x += @divTrunc(@max(0, left), @max(1, spacers));
            continue;
        }
        if (wrap and x + w > r.x + r.w and x > r.x) {
            y += line_h + 1;
            height = y - r.y;
            x = r.x;
            line_h = 0;
        }
        const h = try drawValue(f, item, .{ .x = x, .y = y, .w = w }, key, i);
        line_h = @max(line_h, h);
        x += w + gap + between_extra;
    }
    return height + line_h;
}

fn boxEl(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const pad_x = colsOf(props.numberOr(e, "padding", 0));
    const pad_y = rowsOf(props.numberOr(e, "padding", 0));
    const border = props.boolean(e, "border");
    const bg = if (props.string(e, "background")) |s| f.theme.parse(s) else null;
    const inset: i32 = if (border) 1 else 0;
    const inner: Rect = .{ .x = r.x + inset + pad_x, .y = r.y + inset + pad_y, .w = r.w - 2 * (inset + pad_x) };
    const saved_bg = f.bg;
    defer f.bg = saved_bg;
    if (bg) |b| f.bg = b;
    const content = if (std.mem.eql(u8, props.stringOr(e, "direction", "col"), "row"))
        try row(f, e, inner, key)
    else
        try stack(f, e, inner, key, rowsOf(props.numberOr(e, "gap", 0)));
    const h = content + 2 * (inset + pad_y);
    if (bg) |b| tint(f, r.x, r.y, r.w, h, saved_bg, b);
    if (border) box(f, r.x, r.y, r.w, h, f.theme.border);
    return h;
}

fn grid(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    var columns: i32 = @intFromFloat(std.math.clamp(props.numberOr(e, "columns", 2), 1, 12));
    if (props.number(e, "minChildWidth")) |min_px| {
        const fit = @divTrunc(r.w, @max(1, colsOf(min_px)));
        columns = std.math.clamp(fit, 1, columns);
    }
    // Narrow terminals collapse to fewer columns rather than unreadable slivers.
    columns = @min(columns, @max(1, @divTrunc(r.w, 18)));
    const gap: i32 = 2;
    const cell_w = @divTrunc(r.w - gap * (columns - 1), columns);
    var y = r.y;
    var col: i32 = 0;
    var line_h: i32 = 0;
    for (props.list(e, "children"), 0..) |child, i| {
        if (child == .null) continue;
        const h = try drawValue(f, child, .{ .x = r.x + col * (cell_w + gap), .y = y, .w = cell_w }, key, i);
        line_h = @max(line_h, h);
        col += 1;
        if (col == columns) {
            col = 0;
            y += line_h + rowsOf(props.numberOr(e, "gap", 16));
            line_h = 0;
        }
    }
    return y - r.y + line_h - (if (col == 0 and y > r.y) rowsOf(props.numberOr(e, "gap", 16)) else 0);
}

fn card(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const soft = std.mem.eql(u8, props.stringOr(e, "variant", "outline"), "soft");
    const pad_x: i32 = 2;
    const saved_bg = f.bg;
    defer f.bg = saved_bg;
    if (soft) f.bg = f.theme.surface_soft;
    const inner: Rect = .{ .x = r.x + pad_x, .y = r.y + 1, .w = r.w - 2 * pad_x };
    const content = try stack(f, e, inner, key, rowsOf(props.numberOr(e, "gap", 12)));
    const h = content + 2;
    if (soft) {
        tint(f, r.x, r.y, r.w, h, saved_bg, f.theme.surface_soft);
    } else {
        f.bg = saved_bg;
        box(f, r.x, r.y, r.w, h, f.theme.border);
    }
    return h;
}

fn carousel(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const item_w = @max(12, colsOf(props.numberOr(e, "itemWidth", 240)));
    const gap: i32 = 2;
    const state = widget(f, key);
    const items = props.list(e, "children");
    try f.focusables.append(f.a, .{ .key = key, .kind = .carousel, .element = e, .top = r.y, .bottom = r.y + 1, .form = f.form });
    state.scroll = @min(state.scroll, items.len -| 1);
    var x = r.x;
    var h: i32 = 0;
    for (items[state.scroll..], state.scroll..) |child, i| {
        if (x >= r.x + r.w) break;
        const w = @min(item_w, r.x + r.w - x);
        h = @max(h, try drawValue(f, child, .{ .x = x, .y = r.y, .w = w }, key, i));
        x += item_w + gap;
    }
    if (items.len > 1) {
        const hint = try std.fmt.allocPrint(f.a, "{s} {d}/{d} {s}", .{ if (state.scroll > 0) "‹" else " ", state.scroll + 1, items.len, if (state.scroll + 1 < items.len) "›" else " " });
        _ = text(f, r.x + r.w - @as(i32, @intCast(textWidth(hint))), r.y + h, hint, r.x + r.w, style(f, if (isFocused(f, key)) f.theme.primary else f.theme.muted, .{}));
        h += 1;
    }
    return h;
}

fn popover(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const state = widget(f, key);
    const focused = isFocused(f, key);
    try f.focusables.append(f.a, .{ .key = key, .kind = .popover, .element = e, .top = r.y, .bottom = r.y + 1, .form = f.form });
    const trigger = props.get(e, "trigger");
    var runs: std.ArrayList(Run) = .empty;
    try runs.appendSlice(f.a, try contentRuns(f, trigger, style(f, f.theme.info, .{ .underline = true, .bold = focused })));
    try runs.append(f.a, .{ .text = if (state.open) " ▴" else " ▾", .st = style(f, f.theme.muted, .{}) });
    var h = drawRuns(f, runs.items, r, 1);
    if (state.open) {
        const inner: Rect = .{ .x = r.x + 2, .y = r.y + h + 1, .w = @min(r.w - 4, 60) };
        const saved_bg = f.bg;
        f.bg = f.theme.surface;
        const content = props.get(e, "content");
        const ch = switch (content) {
            .array => |items| blk: {
                var y = inner.y;
                for (items, 0..) |item, i| y += try drawValue(f, item, .{ .x = inner.x, .y = y, .w = inner.w }, key, i);
                break :blk y - inner.y;
            },
            else => try drawValue(f, content, inner, key, 0),
        };
        f.bg = saved_bg;
        tint(f, r.x, r.y + h, inner.w + 4, ch + 2, saved_bg, f.theme.surface);
        box(f, r.x, r.y + h, inner.w + 4, ch + 2, f.theme.primary);
        h += ch + 2;
    }
    return h;
}

// ─── Text components ────────────────────────────────────────────────────────

fn title(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    const size = props.stringOr(e, "size", "md");
    const fg = colorProp(f, e, "color", f.theme.ink);
    const s = props.stringOr(e, "text", "");
    // A big number (2xl, 3xl) in a block font when it fits.
    if (bigfont.wants(size) and bigfont.canRender(s) and bigfont.width(s) <= r.w) {
        return bigfont.draw(f, r.x, r.y, s, style(f, fg, .{ .bold = true }));
    }
    const upper = std.mem.eql(u8, size, "sm");
    var st = style(f, if (std.mem.eql(u8, size, "sm")) f.theme.secondary else fg, .{ .bold = true });
    if (std.mem.eql(u8, size, "xl") or std.mem.eql(u8, size, "2xl") or std.mem.eql(u8, size, "3xl")) st.fg = ink(f, colorProp(f, e, "color", f.theme.ink));
    const shown = if (upper) try std.ascii.allocUpperString(f.a, s) else s;
    const h = drawRuns(f, try contentRuns(f, .{ .string = shown }, st), r, null);
    // Large titles get an accent underline.
    if (std.mem.eql(u8, size, "xl") or std.mem.eql(u8, size, "2xl") or std.mem.eql(u8, size, "3xl")) {
        const w: i32 = @intCast(@min(textWidth(s), @as(usize, @intCast(@max(r.w, 0)))));
        hline(f, r.x, r.y + h, @min(w, 6), '▔', f.theme.primary);
        return h + 1;
    }
    return h;
}

fn textEl(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    const size = props.stringOr(e, "size", "md");
    const weight = props.stringOr(e, "weight", "normal");
    const default_fg = if (std.mem.eql(u8, size, "xs") or std.mem.eql(u8, size, "sm")) f.theme.secondary else f.theme.ink;
    const st = style(f, colorProp(f, e, "color", default_fg), .{
        .bold = !std.mem.eql(u8, weight, "normal"),
        .italic = props.boolean(e, "italic"),
        .strike = props.boolean(e, "lineThrough"),
    });
    const max_lines: ?usize = if (props.number(e, "maxLines")) |m| @intFromFloat(@max(1, m)) else null;
    return drawRuns(f, try contentRuns(f, props.get(e, "text"), st), r, max_lines);
}

fn listItem(f: *Frame, e: *Element, r: Rect, key: []const u8, marker: []const u8, timeline: u8) Allocator.Error!i32 {
    const m = props.string(e, "marker") orelse marker;
    const mw: i32 = @intCast(@max(textWidth(m), 1));
    _ = text(f, r.x, r.y, m, r.x + mw + 1, style(f, if (timeline > 0) f.theme.primary else f.theme.muted, .{ .bold = timeline > 0 }));
    const inner: Rect = .{ .x = r.x + mw + 1, .y = r.y, .w = r.w - mw - 1 };
    var h = drawRuns(f, try contentRuns(f, props.get(e, "title"), style(f, f.theme.ink, .{ .bold = props.get(e, "description") != .null })), inner, null);
    if (props.string(e, "description")) |d| h += drawRuns(f, try contentRuns(f, .{ .string = d }, style(f, f.theme.secondary, .{})), .{ .x = inner.x, .y = r.y + h, .w = inner.w }, null);
    const kids = props.list(e, "children");
    for (kids, 0..) |child, i| h += try drawValue(f, child, .{ .x = inner.x, .y = r.y + h, .w = inner.w }, key, i);
    return h;
}

fn listEl(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const marker = props.stringOr(e, "marker", "bullet");
    const timeline = props.boolean(e, "timeline");
    var y = r.y;
    const items = props.list(e, "items");
    for (items, 0..) |item, i| {
        const m = if (timeline)
            "●"
        else if (std.mem.eql(u8, marker, "number"))
            try std.fmt.allocPrint(f.a, "{d}.", .{i + 1})
        else if (std.mem.eql(u8, marker, "none"))
            ""
        else
            "•";
        const h = switch (item) {
            .element => |el| try listItem(f, el, .{ .x = r.x, .y = y, .w = r.w }, key, m, @intFromBool(timeline)),
            else => blk: {
                const mw: i32 = @intCast(textWidth(m));
                _ = text(f, r.x, y, m, r.x + mw + 1, style(f, if (timeline) f.theme.primary else f.theme.muted, .{}));
                break :blk drawRuns(f, try contentRuns(f, item, style(f, f.theme.ink, .{})), .{ .x = r.x + mw + (if (mw > 0) @as(i32, 1) else 0), .y = y, .w = r.w - mw - 1 }, null);
            },
        };
        // A timeline joins the markers with a line.
        if (timeline and i + 1 < items.len) {
            var yy = y + 1;
            while (yy < y + h + 1) : (yy += 1) put(f, r.x, yy, '│', style(f, f.theme.border, .{}));
            y += h + 1;
        } else y += h;
    }
    return y - r.y;
}

fn markdownEl(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    var y = r.y;
    for (try ui.markdown.blocks(f.a, props.stringOr(e, "text", "")), 0..) |b, i| {
        if (i > 0 and (b.kind == .heading or b.kind == .code)) y += 1;
        switch (b.kind) {
            .heading => y += drawRuns(f, try contentRuns(f, .{ .string = b.text }, style(f, if (b.level == 1) f.theme.primary else f.theme.ink, .{ .bold = true })), .{ .x = r.x, .y = y, .w = r.w }, null),
            .paragraph => y += drawRuns(f, try contentRuns(f, .{ .string = b.text }, style(f, f.theme.ink, .{})), .{ .x = r.x, .y = y, .w = r.w }, null),
            .bullet, .number => {
                const indent: i32 = @as(i32, b.level) * 2;
                const m = if (b.kind == .bullet) "•" else "›";
                _ = text(f, r.x + indent, y, m, r.x + indent + 2, style(f, f.theme.primary, .{}));
                y += drawRuns(f, try contentRuns(f, .{ .string = b.text }, style(f, f.theme.ink, .{})), .{ .x = r.x + indent + 2, .y = y, .w = r.w - indent - 2 }, null);
            },
            .quote => {
                const h = drawRuns(f, try contentRuns(f, .{ .string = b.text }, style(f, f.theme.secondary, .{ .italic = true })), .{ .x = r.x + 2, .y = y, .w = r.w - 2 }, null);
                var yy = y;
                while (yy < y + h) : (yy += 1) put(f, r.x, yy, '▍', style(f, f.theme.primary, .{}));
                y += h;
            },
            .code => y += try codeBlock(f, b.text, "", r.x, y, r.w),
            .rule => {
                hline(f, r.x, y, r.w, '─', f.theme.border);
                y += 1;
            },
        }
    }
    return y - r.y;
}

fn quote(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    var h = drawRuns(f, try contentRuns(f, props.get(e, "text"), style(f, f.theme.ink, .{ .italic = true })), .{ .x = r.x + 2, .y = r.y, .w = r.w - 2 }, null);
    if (props.string(e, "cite")) |c| {
        h += drawRuns(f, &.{.{ .text = try std.fmt.allocPrint(f.a, "— {s}", .{c}), .st = style(f, f.theme.muted, .{}) }}, .{ .x = r.x + 2, .y = r.y + h, .w = r.w - 2 }, null);
    }
    var yy = r.y;
    while (yy < r.y + h) : (yy += 1) put(f, r.x, yy, '▍', style(f, f.theme.primary, .{}));
    return h;
}

fn code(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    return codeBlock(f, props.stringOr(e, "code", ""), props.stringOr(e, "language", ""), r.x, r.y, r.w);
}

fn codeBlock(f: *Frame, src: []const u8, language: []const u8, x: i32, y0: i32, w: i32) Allocator.Error!i32 {
    var y = y0;
    const saved_bg = f.bg;
    f.bg = f.theme.surface_soft;
    defer f.bg = saved_bg;
    if (language.len > 0) {
        _ = text(f, x + w - @as(i32, @intCast(textWidth(language))) - 1, y, language, x + w, style(f, f.theme.muted, .{ .italic = true }));
    }
    var lines = std.mem.splitScalar(u8, src, '\n');
    y += if (language.len > 0) 1 else 0;
    while (lines.next()) |line| {
        _ = text(f, x + 2, y, line, x + w - 1, style(f, f.theme.ink, .{}));
        y += 1;
    }
    const h = y - y0 + 1;
    tint(f, x, y0, w, h, saved_bg, f.theme.surface_soft);
    return h;
}

// ─── Inputs ─────────────────────────────────────────────────────────────────

/// The current value of an input's bound `$variable`.
fn boundValue(f: *Frame, e: *const Element, name: []const u8) Value {
    return switch (props.get(e, name)) {
        .binding => |b| f.rt.bindingValue(b),
        else => |v| v,
    };
}

fn fieldError(f: *Frame, e: *const Element, value_prop: []const u8) Allocator.Error!?[]const u8 {
    const form_key = f.form orelse return null;
    if (!f.submitted.contains(form_key)) return null;
    const rules = try openui.rules.parse(f.a, props.get(e, "rules"));
    return openui.rules.validate(f.a, boundValue(f, e, value_prop), rules);
}

fn labelLine(f: *Frame, e: *const Element, r: Rect) i32 {
    const label = props.string(e, "label") orelse return 0;
    _ = text(f, r.x, r.y, label, r.x + r.w, style(f, f.theme.secondary, .{ .bold = true }));
    return 1;
}

fn input(f: *Frame, e: *Element, r: Rect, key: []const u8, lines: i32) Allocator.Error!i32 {
    var h = labelLine(f, e, r);
    const focused = isFocused(f, key);
    const field_y = r.y + h;
    const v = boundValue(f, e, "value");
    const s = props.display(v, f.a);
    const placeholder = props.stringOr(e, "placeholder", if (std.mem.eql(u8, e.type_name, "DatePicker")) "YYYY-MM-DD" else "");
    const field_bg = if (focused) Rgb.mix(f.theme.surface_soft, f.theme.primary, 0.12) else f.theme.surface_soft;
    fillRect(f, r.x, field_y, r.w, lines, ink(f, field_bg));
    put(f, r.x, field_y, '▏', style(f, if (focused) f.theme.primary else f.theme.border, .{}));
    const inner: Rect = .{ .x = r.x + 2, .y = field_y, .w = r.w - 3 };
    if (s.len == 0) {
        _ = text(f, inner.x, field_y, placeholder, inner.x + inner.w, style(f, f.theme.muted, .{ .italic = true }));
    } else if (lines > 1) {
        _ = drawRuns(f, &.{.{ .text = s, .st = style(f, f.theme.ink, .{}) }}, inner, @intCast(lines));
    } else {
        // Keep the end of long text (where typing happens) in view.
        var shown = s;
        while (textWidth(shown) > @as(usize, @intCast(@max(inner.w - 1, 1)))) {
            const step = std.unicode.utf8ByteSequenceLength(shown[0]) catch 1;
            shown = shown[@min(step, shown.len)..];
        }
        _ = text(f, inner.x, field_y, shown, inner.x + inner.w, style(f, f.theme.ink, .{}));
    }
    if (focused) {
        f.animating = true;
        const blink = @mod(f.time, 1.0) < 0.6;
        const cx = inner.x + @as(i32, @intCast(@min(textWidth(s), @as(usize, @intCast(@max(inner.w - 1, 0))))));
        if (blink) put(f, cx, field_y, '▎', style(f, f.theme.primary, .{}));
    }
    try f.focusables.append(f.a, .{ .key = key, .kind = if (lines > 1) .textarea else .input, .element = e, .top = r.y, .bottom = field_y + lines, .form = f.form });
    h += lines;
    if (try fieldError(f, e, "value")) |msg| {
        _ = text(f, r.x, r.y + h, try std.fmt.allocPrint(f.a, "⚠ {s}", .{msg}), r.x + r.w, style(f, f.theme.danger, .{}));
        h += 1;
    }
    return h;
}

/// The options of a Select, SegmentedControl, or RadioGroup: strings or
/// `{value, label, description?}`.
const Option = struct { value: []const u8, label: []const u8, description: ?[]const u8 = null };

fn options(f: *Frame, e: *const Element) Allocator.Error![]const Option {
    var out: std.ArrayList(Option) = .empty;
    for (props.list(e, "options")) |o| switch (o) {
        .string => |s| try out.append(f.a, .{ .value = s, .label = s }),
        .object => {
            const v = o.get("value") orelse continue;
            const value = props.display(v, f.a);
            const label = if (o.get("label")) |l| props.display(l, f.a) else value;
            const desc = if (o.get("description")) |d| props.display(d, f.a) else null;
            try out.append(f.a, .{ .value = value, .label = label, .description = desc });
        },
        else => {},
    };
    return out.items;
}

fn selectedIndex(opts: []const Option, v: Value) ?usize {
    if (v != .string) return null;
    for (opts, 0..) |o, i| if (std.mem.eql(u8, o.value, v.string)) return i;
    return null;
}

fn select(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    var h = labelLine(f, e, r);
    const focused = isFocused(f, key);
    const state = widget(f, key);
    const opts = try options(f, e);
    const current = selectedIndex(opts, boundValue(f, e, "value"));
    const field_y = r.y + h;
    fillRect(f, r.x, field_y, r.w, 1, ink(f, if (focused) Rgb.mix(f.theme.surface_soft, f.theme.primary, 0.12) else f.theme.surface_soft));
    put(f, r.x, field_y, '▏', style(f, if (focused) f.theme.primary else f.theme.border, .{}));
    const shown = if (current) |c| opts[c].label else props.stringOr(e, "placeholder", "Select…");
    _ = text(f, r.x + 2, field_y, shown, r.x + r.w - 3, style(f, if (current != null) f.theme.ink else f.theme.muted, .{}));
    put(f, r.x + r.w - 2, field_y, if (state.open) '▴' else '▾', style(f, f.theme.secondary, .{}));
    h += 1;
    if (state.open and focused) {
        for (opts, 0..) |o, i| {
            const hl = i == state.highlighted;
            const y = r.y + h;
            fillRect(f, r.x, y, r.w, 1, ink(f, if (hl) Rgb.mix(f.theme.surface, f.theme.primary, 0.25) else f.theme.surface));
            _ = text(f, r.x + 2, y, if (current == i) "✓" else " ", r.x + 4, style(f, f.theme.primary, .{}));
            _ = text(f, r.x + 4, y, o.label, r.x + r.w - 1, style(f, f.theme.ink, .{ .bold = hl }));
            h += 1;
        }
    }
    try f.focusables.append(f.a, .{ .key = key, .kind = .select, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    if (try fieldError(f, e, "value")) |msg| {
        _ = text(f, r.x, r.y + h, try std.fmt.allocPrint(f.a, "⚠ {s}", .{msg}), r.x + r.w, style(f, f.theme.danger, .{}));
        h += 1;
    }
    return h;
}

fn segmented(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const opts = try options(f, e);
    const current = selectedIndex(opts, boundValue(f, e, "value"));
    var x = r.x;
    const block = props.boolean(e, "block");
    const each_w: i32 = if (block and opts.len > 0) @divTrunc(r.w, @as(i32, @intCast(opts.len))) else 0;
    for (opts, 0..) |o, i| {
        const sel = current == i;
        const w = if (block) each_w else @as(i32, @intCast(textWidth(o.label))) + 4;
        const bg = if (sel) f.theme.primary else f.theme.surface_soft;
        fillRect(f, x, r.y, w, 1, ink(f, bg));
        const lw: i32 = @intCast(textWidth(o.label));
        _ = text(f, x + @divTrunc(w - lw, 2), r.y, o.label, x + w, style(f, if (sel) f.theme.primary_ink else f.theme.secondary, .{ .bold = sel }));
        x += w;
    }
    if (focused) hline(f, r.x, r.y + 1, x - r.x, '▔', f.theme.primary);
    try f.focusables.append(f.a, .{ .key = key, .kind = .segmented, .element = e, .top = r.y, .bottom = r.y + 1, .form = f.form });
    return if (focused) 2 else 1;
}

fn slider(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const lo = props.numberOr(e, "min", 0);
    const hi = props.numberOr(e, "max", 100);
    const v = std.math.clamp(boundValue(f, e, "value").toNumber(), lo, hi);
    const unit = props.stringOr(e, "unit", "");
    var vbuf: [32]u8 = undefined;
    const num = openui.ecma.numberToString(&vbuf, @round(v * 100) / 100);
    const shown = if (unit.len > 0 and (unit[0] == '$' or std.mem.eql(u8, unit, "€") or std.mem.eql(u8, unit, "£")))
        try std.fmt.allocPrint(f.a, "{s}{s}", .{ unit, num })
    else
        try std.fmt.allocPrint(f.a, "{s}{s}", .{ num, unit });
    var h: i32 = 0;
    if (props.string(e, "label")) |label| {
        _ = text(f, r.x, r.y, label, r.x + r.w, style(f, f.theme.secondary, .{ .bold = true }));
        h = 1;
    }
    const sw: i32 = @intCast(textWidth(shown));
    _ = text(f, r.x + r.w - sw, r.y, shown, r.x + r.w, style(f, f.theme.primary, .{ .bold = true }));
    if (h == 0) h = 1;
    const track_y = r.y + h;
    const track_w = r.w;
    const pos: f64 = if (hi > lo) (v - lo) / (hi - lo) else 0;
    const animated = f.motion.value(try std.fmt.allocPrint(f.a, "{s}#knob", .{key}), pos, pos);
    const knob: i32 = @intFromFloat(@round(animated * @as(f64, @floatFromInt(track_w - 1))));
    var i: i32 = 0;
    while (i < track_w) : (i += 1) {
        const filled = i < knob;
        put(f, r.x + i, track_y, if (filled) '━' else '─', style(f, if (filled) f.theme.primary else f.theme.border, .{}));
    }
    put(f, r.x + knob, track_y, '●', style(f, if (focused) f.theme.ink else f.theme.primary, .{ .bold = true }));
    h += 1;
    // Marks below the track.
    var any_mark = false;
    for (props.list(e, "marks")) |m| {
        if (m != .object) continue;
        const mv = (m.get("value") orelse continue).toNumber();
        const label = props.display(m.get("label") orelse .null, f.a);
        const mx = r.x + @as(i32, @intFromFloat(@round(std.math.clamp((mv - lo) / @max(hi - lo, 1e-9), 0, 1) * @as(f64, @floatFromInt(track_w - 1)))));
        const lw: i32 = @intCast(textWidth(label));
        _ = text(f, std.math.clamp(mx - @divTrunc(lw, 2), r.x, r.x + r.w - lw), r.y + h, label, r.x + r.w, style(f, f.theme.muted, .{}));
        any_mark = true;
    }
    if (any_mark) h += 1;
    try f.focusables.append(f.a, .{ .key = key, .kind = .slider, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    return h;
}

fn checkbox(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const checked = boundValue(f, e, "checked").truthy();
    const mark: []const u8 = if (checked) "☑" else "☐";
    _ = text(f, r.x, r.y, mark, r.x + 2, style(f, if (checked) f.theme.success else f.theme.secondary, .{ .bold = focused }));
    const label = props.stringOr(e, "label", "");
    const strike = checked and props.boolean(e, "lineThrough");
    const h = drawRuns(f, try contentRuns(f, .{ .string = label }, style(f, if (strike) f.theme.muted else f.theme.ink, .{ .strike = strike, .bold = focused })), .{ .x = r.x + 2, .y = r.y, .w = r.w - 2 }, null);
    try f.focusables.append(f.a, .{ .key = key, .kind = .checkbox, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    return h;
}

fn radio(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    var h = labelLine(f, e, r);
    const opts = try options(f, e);
    const current = selectedIndex(opts, boundValue(f, e, "value"));
    const variant = props.stringOr(e, "variant", "list");
    if (std.mem.eql(u8, variant, "pills")) {
        var x = r.x;
        for (opts, 0..) |o, i| {
            const sel = current == i;
            const w: i32 = @as(i32, @intCast(textWidth(o.label))) + 2;
            fillRect(f, x, r.y + h, w, 1, ink(f, if (sel) Rgb.mix(f.bg, f.theme.primary, 0.3) else f.theme.surface_soft));
            _ = text(f, x + 1, r.y + h, o.label, x + w, style(f, if (sel) f.theme.primary else f.theme.secondary, .{ .bold = sel }));
            x += w + 1;
        }
        h += 1;
    } else {
        for (opts, 0..) |o, i| {
            const sel = current == i;
            const cards = std.mem.eql(u8, variant, "cards");
            const y = r.y + h;
            _ = text(f, r.x + @as(i32, if (cards) 2 else 0), y + @as(i32, if (cards) 1 else 0), if (sel) "◉" else "○", r.x + 4, style(f, if (sel) f.theme.primary else f.theme.muted, .{}));
            const tx = r.x + @as(i32, if (cards) 4 else 2);
            var ih = drawRuns(f, &.{.{ .text = o.label, .st = style(f, f.theme.ink, .{ .bold = sel }) }}, .{ .x = tx, .y = y + @as(i32, if (cards) 1 else 0), .w = r.w - (tx - r.x) - 2 }, null);
            if (o.description) |d| ih += drawRuns(f, &.{.{ .text = d, .st = style(f, f.theme.secondary, .{}) }}, .{ .x = tx, .y = y + ih + @as(i32, if (cards) 1 else 0), .w = r.w - (tx - r.x) - 2 }, null);
            if (cards) {
                box(f, r.x, y, r.w, ih + 2, if (sel) f.theme.primary else f.theme.border);
                ih += 2;
            }
            h += ih;
        }
    }
    if (focused) put(f, r.x - 1, r.y, '▸', style(f, f.theme.primary, .{}));
    try f.focusables.append(f.a, .{ .key = key, .kind = .radio, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    if (try fieldError(f, e, "value")) |msg| {
        _ = text(f, r.x, r.y + h, try std.fmt.allocPrint(f.a, "⚠ {s}", .{msg}), r.x + r.w, style(f, f.theme.danger, .{}));
        h += 1;
    }
    return h;
}

fn button(f: *Frame, e: *Element, r: Rect, key: []const u8, kind: FocusKind) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const icon_only = std.mem.eql(u8, e.type_name, "IconButton");
    const disabled = props.boolean(e, "disabled") or f.rt.streaming;
    const variant = props.stringOr(e, "variant", if (icon_only) "outline" else "solid");
    const accent = accentOf(f, props.stringOr(e, "color", "primary"));
    const glyph: ?[]const u8 = if (props.string(e, "icon")) |i| ui.icons.glyph(i) else null;
    const label = if (icon_only) (glyph orelse "•") else props.stringOr(e, "label", "");
    const content = if (glyph != null and !icon_only) try std.fmt.allocPrint(f.a, "{s} {s}", .{ glyph.?, label }) else label;
    const cw: i32 = @intCast(textWidth(content));
    const w = if (props.boolean(e, "block")) r.w else @min(r.w, cw + 4);
    const solid = std.mem.eql(u8, variant, "solid");
    const soft = std.mem.eql(u8, variant, "soft");
    var bg: ?Rgb = if (solid) accent else if (soft) Rgb.mix(f.bg, accent, 0.18) else null;
    var fg = if (solid) f.theme.primary_ink else accent;
    if (focused) bg = if (bg) |b| Rgb.mix(b, f.theme.ink, 0.18) else Rgb.mix(f.bg, accent, 0.18);
    if (disabled) {
        fg = f.theme.muted;
        bg = if (bg != null) f.theme.surface_soft else null;
    }
    if (bg) |b| fillRect(f, r.x, r.y, w, 1, ink(f, b));
    const tx = r.x + @divTrunc(w - cw, 2);
    _ = text(f, tx, r.y, content, r.x + w, style(f, fg, .{ .bold = solid or focused }));
    if (std.mem.eql(u8, variant, "outline") and !focused) {
        put(f, r.x, r.y, '[', style(f, f.theme.border, .{}));
        put(f, r.x + w - 1, r.y, ']', style(f, f.theme.border, .{}));
    }
    if (!disabled) try f.focusables.append(f.a, .{ .key = key, .kind = kind, .element = e, .top = r.y, .bottom = r.y + 1, .form = f.form });
    return 1;
}

fn pressable(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const selected = props.boolean(e, "selected");
    const pad_x = @max(1, colsOf(props.numberOr(e, "padding", 8)));
    const inner: Rect = .{ .x = r.x + pad_x, .y = r.y + 1, .w = r.w - 2 * pad_x };
    const saved_bg = f.bg;
    const bg = if (props.string(e, "background")) |s| f.theme.parse(s) else null;
    if (bg) |b| f.bg = b;
    const content = try stack(f, e, inner, key, 0);
    f.bg = saved_bg;
    const h = content + 2;
    if (bg) |b| tint(f, r.x, r.y, r.w, h, saved_bg, b);
    box(f, r.x, r.y, r.w, h, if (focused) f.theme.ink else if (selected) f.theme.primary else f.theme.border);
    try f.focusables.append(f.a, .{ .key = key, .kind = .pressable, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    return h;
}

fn timer(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const state = widget(f, key);
    const seconds: i64 = @intFromFloat(@max(0, boundValue(f, e, "seconds").toNumber()));
    var h: i32 = 0;
    if (props.string(e, "label")) |label| {
        _ = text(f, r.x, r.y, label, r.x + r.w, style(f, f.theme.secondary, .{ .bold = true }));
        h = 1;
    }
    const clock = try std.fmt.allocPrint(f.a, "{d:0>2}:{d:0>2}", .{ @divTrunc(seconds, 60), @mod(seconds, 60) });
    h += bigfont.draw(f, r.x, r.y + h, clock, style(f, if (seconds == 0) f.theme.success else f.theme.ink, .{ .bold = true }));
    const controls = if (state.running) "⏸ pause   r reset" else "▶ start   r reset";
    _ = text(f, r.x, r.y + h, controls, r.x + r.w, style(f, if (focused) f.theme.primary else f.theme.muted, .{ .bold = focused }));
    h += 1;
    if (state.running) f.animating = true;
    try f.focusables.append(f.a, .{ .key = key, .kind = .timer, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    return h;
}

fn form(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const saved = f.form;
    f.form = key;
    defer f.form = saved;
    return stack(f, e, r, key, 1);
}

fn flashcard(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const focused = isFocused(f, key);
    const state = widget(f, key);
    const face = props.get(e, if (state.flipped) "back" else "front");
    const inner: Rect = .{ .x = r.x + 3, .y = r.y + 2, .w = r.w - 6 };
    const saved_bg = f.bg;
    const card_bg = if (state.flipped) Rgb.mix(f.theme.surface_soft, f.theme.primary, 0.15) else f.theme.surface_soft;
    f.bg = card_bg;
    var ch = switch (face) {
        .array => |items| blk: {
            var y = inner.y;
            for (items, 0..) |item, i| y += try drawValue(f, item, .{ .x = inner.x, .y = y, .w = inner.w }, key, i);
            break :blk y - inner.y;
        },
        else => try drawValue(f, face, inner, key, 0),
    };
    if (!state.flipped) if (props.string(e, "hint")) |hint| {
        ch += 1;
        ch += drawRuns(f, &.{.{ .text = hint, .st = style(f, f.theme.muted, .{ .italic = true }) }}, .{ .x = inner.x, .y = inner.y + ch, .w = inner.w }, null);
    };
    const corner = if (state.flipped) "↻ back" else "↻ flip";
    _ = text(f, r.x + r.w - 9, r.y + 1, corner, r.x + r.w - 1, style(f, if (focused) f.theme.primary else f.theme.muted, .{}));
    f.bg = saved_bg;
    const h = ch + 4;
    tint(f, r.x, r.y, r.w, h, saved_bg, card_bg);
    if (focused) box(f, r.x, r.y, r.w, h, f.theme.primary);
    try f.focusables.append(f.a, .{ .key = key, .kind = .flashcard, .element = e, .top = r.y, .bottom = r.y + h, .form = f.form });
    return h;
}

fn image(f: *Frame, e: *Element, r: Rect) Allocator.Error!i32 {
    // Terminals cannot show photos portably: a framed placeholder with the alt text.
    const ratio = std.math.clamp(props.numberOr(e, "aspectRatio", 1.5), 0.2, 5);
    const h: i32 = std.math.clamp(@as(i32, @intFromFloat(@as(f64, @floatFromInt(r.w)) / ratio / 2.2)), 3, 14);
    fillRect(f, r.x, r.y, r.w, h, ink(f, f.theme.surface_soft));
    const alt = props.stringOr(e, "alt", "image");
    const label = try std.fmt.allocPrint(f.a, "▨ {s}", .{alt});
    const lw: i32 = @intCast(@min(textWidth(label), @as(usize, @intCast(@max(r.w - 2, 0)))));
    _ = text(f, r.x + @divTrunc(r.w - lw, 2), r.y + @divTrunc(h, 2), label, r.x + r.w - 1, style(f, f.theme.muted, .{ .italic = true }));
    return h;
}

// ─── Table ──────────────────────────────────────────────────────────────────

fn table(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const columns = props.list(e, "columns");
    const rows = props.list(e, "rows");
    if (columns.len == 0) return 0;
    const n = columns.len;
    // Column widths: header and content, shrunk proportionally to fit.
    const widths = try f.a.alloc(i32, n);
    const numeric = try f.a.alloc(bool, n);
    for (columns, widths, numeric) |c, *w, *num| {
        w.* = @intCast(textWidth(props.display(c, f.a)));
        num.* = rows.len > 0;
    }
    for (rows) |rowv| {
        if (rowv != .array) continue;
        for (rowv.array[0..@min(n, rowv.array.len)], 0..) |cell, i| {
            const s = cellText(f, cell);
            widths[i] = @max(widths[i], @as(i32, @intCast(textWidth(s))));
            if (cell != .number and !(cell == .string and cell.string.len == 0)) numeric[i] = false;
        }
    }
    var total: i32 = 0;
    for (widths) |w| total += w;
    const gaps: i32 = @intCast(3 * (n - 1));
    const avail = r.w - gaps;
    if (total > avail and total > 0) {
        for (widths) |*w| w.* = @max(3, @divTrunc(w.* * avail, total));
    }
    var y = r.y;
    var x = r.x;
    for (columns, widths, 0..) |c, w, i| {
        _ = text(f, x, y, props.display(c, f.a), x + w, style(f, f.theme.secondary, .{ .bold = true }));
        x += w + 3;
        _ = i;
    }
    y += 1;
    hline(f, r.x, y, @min(r.w, total + gaps), '─', f.theme.border);
    y += 1;
    for (rows, 0..) |rowv, ri| {
        if (rowv != .array) continue;
        x = r.x;
        if (ri % 2 == 1) fillRect(f, r.x, y, @min(r.w, total + gaps), 1, ink(f, Rgb.mix(f.bg, f.theme.surface_soft, 0.6)));
        for (widths, numeric, 0..) |w, num, i| {
            const cell: Value = if (i < rowv.array.len) rowv.array[i] else .null;
            if (cell == .element) {
                _ = try drawElement(f, cell.element, .{ .x = x, .y = y, .w = w }, key, ri * n + i);
            } else {
                const s = cellText(f, cell);
                const sw: i32 = @intCast(textWidth(s));
                const cx = if (num) x + w - @min(sw, w) else x;
                _ = text(f, cx, y, s, x + w, style(f, if (num) f.theme.ink else f.theme.ink, .{}));
            }
            x += w + 3;
        }
        y += 1;
    }
    return y - r.y;
}

fn cellText(f: *Frame, v: Value) []const u8 {
    return switch (v) {
        .number => |x| blk: {
            const buf = f.a.alloc(u8, 32) catch break :blk "";
            break :blk ui.chart.formatCompact(buf, x);
        },
        // A badge draws with a space on each side.
        .element => |e| if (std.mem.eql(u8, e.type_name, "Badge"))
            std.fmt.allocPrint(f.a, " {s} ", .{props.stringOr(e, "text", "")}) catch ""
        else
            props.stringOr(e, "text", props.stringOr(e, "label", e.type_name)),
        else => props.display(v, f.a),
    };
}

// ─── Chart ──────────────────────────────────────────────────────────────────

fn legend(f: *Frame, c: *const ui.chart.Chart, x0: i32, y: i32, w: i32) Allocator.Error!i32 {
    var x = x0;
    for (c.series, 0..) |s, i| {
        const label = try std.fmt.allocPrint(f.a, "● {s}", .{s.name});
        const lw: i32 = @intCast(textWidth(label));
        if (x + lw > x0 + w and x > x0) break;
        _ = text(f, x, y, "●", x + 1, style(f, f.theme.seriesColor(i), .{}));
        _ = text(f, x + 2, y, s.name, x0 + w, style(f, f.theme.secondary, .{}));
        x += lw + 3;
    }
    return 1;
}

fn chart(f: *Frame, e: *Element, r: Rect, key: []const u8) Allocator.Error!i32 {
    const c = try ui.chart.read(f.a, e);
    if (c.categories.len == 0 or c.series.len == 0) {
        // Data still streaming: reserve the space so nothing below jumps.
        const h = if (c.height) |px| std.math.clamp(rowsOf(px), 6, 20) else 10;
        _ = text(f, r.x, r.y, "▁▂▃ loading data", r.x + r.w, style(f, f.theme.muted, .{ .italic = true }));
        return h;
    }
    return switch (c.kind) {
        .pie, .donut => pie(f, &c, r, key),
        .bar => bars(f, &c, r, key),
        else => plot(f, &c, r, key),
    };
}

fn animatedValue(f: *Frame, key: []const u8, si: usize, i: usize, v: f64) Allocator.Error!f64 {
    return f.motion.value(try std.fmt.allocPrint(f.a, "{s}#{d}.{d}", .{ key, si, i }), v, 0);
}

/// Y axis labels on the left; returns their width.
fn yAxis(f: *Frame, ticks: ui.chart.Ticks, x: i32, y: i32, plot_h: i32, percent: bool) Allocator.Error!i32 {
    var label_w: i32 = 0;
    const count = ticks.count();
    for (0..count) |i| {
        var buf: [32]u8 = undefined;
        const v = ticks.at(i);
        const s = if (percent) try std.fmt.allocPrint(f.a, "{s}%", .{ui.chart.formatCompact(&buf, v * 100)}) else try f.a.dupe(u8, ui.chart.formatCompact(&buf, v));
        label_w = @max(label_w, @as(i32, @intCast(textWidth(s))));
    }
    for (0..count) |i| {
        var buf: [32]u8 = undefined;
        const v = ticks.at(i);
        const s = try f.a.dupe(u8, ui.chart.formatCompact(&buf, v));
        const frac = (v - ticks.min) / (ticks.max - ticks.min);
        const ty = y + plot_h - 1 - @as(i32, @intFromFloat(@round(frac * @as(f64, @floatFromInt(plot_h - 1)))));
        const sw: i32 = @intCast(textWidth(s));
        _ = text(f, x + label_w - sw, ty, s, x + label_w, style(f, f.theme.muted, .{}));
    }
    return label_w + 1;
}

fn bars(f: *Frame, c: *const ui.chart.Chart, r: Rect, key: []const u8) Allocator.Error!i32 {
    const plot_h: i32 = if (c.height) |px| std.math.clamp(rowsOf(px), 5, 24) else 10;
    const range = c.range();
    const ticks = ui.chart.niceTicks(range.min, range.max, 4);
    const axis_w = try yAxis(f, ticks, r.x, r.y, plot_h, false);
    const px = r.x + axis_w + 1;
    const pw = r.w - axis_w - 1;
    const groups: i32 = @intCast(c.categories.len);
    const per_group: i32 = if (c.stacked) 1 else @intCast(c.series.len);
    const group_w = @max(per_group, @divTrunc(pw, groups));
    const bar_w = @max(1, @divTrunc(group_w - 1, per_group));
    const span = ticks.max - ticks.min;
    const zero_row: f64 = (0 - ticks.min) / span * @as(f64, @floatFromInt(plot_h));
    // Gridlines.
    for (0..ticks.count()) |i| {
        const frac = (ticks.at(i) - ticks.min) / span;
        const ty = r.y + plot_h - 1 - @as(i32, @intFromFloat(@round(frac * @as(f64, @floatFromInt(plot_h - 1)))));
        hline(f, px, ty, pw, '┈', Rgb.mix(f.bg, f.theme.border, 0.6));
    }
    const eighths = [_]u21{ ' ', '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█' };
    for (c.categories, 0..) |_, gi| {
        var base: f64 = 0;
        for (c.series, 0..) |s, si| {
            const v = try animatedValue(f, key, si, gi, s.values[gi]);
            const color = f.theme.seriesColor(si);
            const bx = px + @as(i32, @intCast(gi)) * group_w + (if (c.stacked) 0 else @as(i32, @intCast(si)) * bar_w);
            // Heights in eighths of a row, from the zero line (or the stack below).
            const from = (base - ticks.min) / span * @as(f64, @floatFromInt(plot_h)) * 8;
            const to = (base + v - ticks.min) / span * @as(f64, @floatFromInt(plot_h)) * 8;
            if (c.stacked) base += v;
            const lo_e: i64 = @intFromFloat(@round(@min(from, to)));
            const hi_e: i64 = @intFromFloat(@round(@max(from, to)));
            _ = zero_row;
            var row_i: i64 = @divFloor(lo_e, 8);
            while (row_i * 8 < hi_e) : (row_i += 1) {
                const cell_lo = row_i * 8;
                const fill_n = @min(hi_e, cell_lo + 8) - @max(lo_e, cell_lo);
                if (fill_n <= 0) continue;
                const ty = r.y + plot_h - 1 - @as(i32, @intCast(row_i));
                // Partial cells grow from the bottom: the top cell uses the eighth blocks.
                const glyph = if (fill_n >= 8 or lo_e > cell_lo) eighths[8] else eighths[@intCast(fill_n)];
                var bxx: i32 = 0;
                while (bxx < bar_w) : (bxx += 1) put(f, bx + bxx, ty, glyph, style(f, color, .{}));
            }
        }
    }
    // Category labels, thinned out when they would collide.
    const label_y = r.y + plot_h;
    var next_free = px;
    for (c.categories, 0..) |cat, gi| {
        const cx = px + @as(i32, @intCast(gi)) * group_w;
        const lw: i32 = @intCast(@min(textWidth(cat), @as(usize, @intCast(@max(group_w + 4, 1)))));
        if (cx < next_free) continue;
        _ = text(f, cx, label_y, cat, cx + lw, style(f, f.theme.muted, .{}));
        next_free = cx + lw + 1;
    }
    var h = plot_h + 1;
    if (c.series.len > 1) h += try legend(f, c, px, r.y + h, pw);
    return h;
}

fn plot(f: *Frame, c: *const ui.chart.Chart, r: Rect, key: []const u8) Allocator.Error!i32 {
    const plot_h: i32 = if (c.height) |px| std.math.clamp(rowsOf(px), 5, 24) else 10;
    const range = c.range();
    const ticks = ui.chart.niceTicks(range.min, range.max, 4);
    const axis_w = try yAxis(f, ticks, r.x, r.y, plot_h, false);
    const px = r.x + axis_w + 1;
    const pw = @max(4, r.w - axis_w - 1);
    var canvas = try Canvas.init(f.a, @intCast(pw), @intCast(plot_h));
    const W: f64 = @floatFromInt(canvas.width - 1);
    const H: f64 = @floatFromInt(canvas.height - 1);
    const span = ticks.max - ticks.min;
    const n = c.categories.len;
    const xr = c.xRange();
    const xpos = struct {
        fn at(chart_: *const ui.chart.Chart, i: usize, w: f64, xrange: anytype) f64 {
            if (chart_.kind == .scatter) return (chart_.xs[i] - xrange.min) / (xrange.max - xrange.min) * w;
            if (chart_.categories.len <= 1) return w / 2;
            return @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(chart_.categories.len - 1)) * w;
        }
    }.at;
    // Gridlines (dotted) under everything.
    for (0..ticks.count()) |ti| {
        const yy = H - (ticks.at(ti) - ticks.min) / span * H;
        var xx: f64 = 0;
        while (xx <= W) : (xx += 4) canvas.set(xx, yy, Rgb.mix(f.bg, f.theme.border, 0.7));
    }
    // Every series' points, animated toward their values.
    const series_ys = try f.a.alloc([]f64, c.series.len);
    const series_bases = try f.a.alloc([]f64, c.series.len);
    for (c.series, series_ys, series_bases, 0..) |s, *ys, *bases, si| {
        ys.* = try f.a.alloc(f64, n);
        bases.* = try f.a.alloc(f64, n);
        for (0..n) |i| {
            const v = try animatedValue(f, key, si, i, s.values[i]);
            var base: f64 = 0;
            if (c.stacked) {
                for (0..si) |below| base += c.series[below].values[i];
            }
            bases.*[i] = H - (base - ticks.min) / span * H;
            ys.*[i] = H - (base + v - ticks.min) / span * H;
        }
    }
    // Area fills first, as a light dot texture, so every line stays visible on top.
    if (c.kind == .area) {
        var si = c.series.len;
        while (si > 0) {
            si -= 1;
            const tint_rgb = Rgb.mix(f.bg, ink(f, f.theme.seriesColor(si)), 0.55);
            const xs = try f.a.alloc(f64, n * 2);
            const yv = try f.a.alloc(f64, n * 2);
            for (0..n) |i| {
                xs[i] = xpos(c, i, W, xr);
                yv[i] = series_ys[si][i];
                xs[n + i] = xpos(c, n - 1 - i, W, xr);
                yv[n + i] = series_bases[si][n - 1 - i];
            }
            var fill = try Canvas.init(f.a, @intCast(pw), @intCast(plot_h));
            fill.fillPolygon(xs, yv, tint_rgb);
            for (fill.dots, 0..) |d, idx| {
                const dx = idx % fill.width;
                const dy = idx / fill.width;
                if (d != null and (dx + dy) % 2 == 0) canvas.dots[idx] = d;
            }
        }
    }
    for (c.series, 0..) |_, si| {
        const color = ink(f, f.theme.seriesColor(si));
        const ys = series_ys[si];
        if (c.kind == .scatter) {
            for (0..n) |i| canvas.fillEllipse(xpos(c, i, W, xr), ys[i], 1.6, 1.6, color);
        } else {
            for (1..n) |i| canvas.line(xpos(c, i - 1, W, xr), ys[i - 1], xpos(c, i, W, xr), ys[i], color);
            if (n == 1) canvas.fillEllipse(xpos(c, 0, W, xr), ys[0], 1.5, 1.5, color);
        }
    }
    if (visible(f, r.y) or visible(f, r.y + plot_h - 1)) {
        // Blit row by row so clipping against the viewport stays correct.
        var sub = canvas;
        for (0..@intCast(plot_h)) |ry| {
            const doc_y = r.y + @as(i32, @intCast(ry));
            if (!visible(f, doc_y)) continue;
            sub.dots = canvas.dots[ry * 4 * canvas.width .. (ry + 1) * 4 * canvas.width];
            sub.height = 4;
            sub.blit(f.screen, px, doc_y + f.origin, null);
        }
    }
    // X labels: first, middle, last (or every one when they fit).
    const label_y = r.y + plot_h;
    var next_free = px;
    const step = @max(1, n / @max(1, @as(usize, @intCast(@divTrunc(pw, 8)))));
    var i: usize = 0;
    while (i < n) : (i += step) {
        const cat = c.categories[i];
        const lx = px + @as(i32, @intFromFloat(xpos(c, i, W, xr) / 2)) - @divTrunc(@as(i32, @intCast(textWidth(cat))), 2);
        const cx = std.math.clamp(lx, px, px + pw - @as(i32, @intCast(@min(textWidth(cat), @as(usize, @intCast(pw))))));
        if (cx < next_free) continue;
        next_free = text(f, cx, label_y, cat, px + pw, style(f, f.theme.muted, .{})) + 1;
    }
    var h = plot_h + 1;
    if (c.series.len > 1) h += try legend(f, c, px, r.y + h, pw);
    return h;
}

fn pie(f: *Frame, c: *const ui.chart.Chart, r: Rect, key: []const u8) Allocator.Error!i32 {
    const rows: i32 = 9;
    const cols: i32 = 20;
    var canvas = try Canvas.init(f.a, @intCast(cols), @intCast(rows));
    const cx: f64 = @as(f64, @floatFromInt(canvas.width)) / 2;
    const cy: f64 = @as(f64, @floatFromInt(canvas.height)) / 2;
    // Terminal cells are about twice as tall as wide: braille dots are near square.
    const radius = @min(cx, cy) - 0.5;
    const slices = c.slices();
    const values = try f.a.alloc(f64, slices.len);
    var total: f64 = 0;
    for (slices, values, 0..) |v, *o, i| {
        o.* = @max(0, try animatedValue(f, key, 0, i, v));
        total += o.*;
    }
    if (total <= 0) total = 1;
    const hole = if (c.kind == .donut) radius * 0.55 else 0;
    var y: f64 = 0;
    while (y < @as(f64, @floatFromInt(canvas.height))) : (y += 1) {
        var x: f64 = 0;
        while (x < @as(f64, @floatFromInt(canvas.width))) : (x += 1) {
            const dx = x + 0.5 - cx;
            const dy = y + 0.5 - cy;
            const d = @sqrt(dx * dx + dy * dy);
            if (d > radius or d < hole) continue;
            // Angle from 12 o'clock, clockwise.
            var ang = std.math.atan2(dx, -dy);
            if (ang < 0) ang += std.math.tau;
            const at = ang / std.math.tau * total;
            var acc: f64 = 0;
            for (values, 0..) |v, i| {
                acc += v;
                if (at <= acc) {
                    canvas.set(x, y, ink(f, f.theme.seriesColor(i)));
                    break;
                }
            }
        }
    }
    for (0..@intCast(rows)) |ry| {
        const doc_y = r.y + @as(i32, @intCast(ry));
        if (!visible(f, doc_y)) continue;
        var sub = canvas;
        sub.dots = canvas.dots[ry * 4 * canvas.width .. (ry + 1) * 4 * canvas.width];
        sub.height = 4;
        sub.blit(f.screen, r.x, doc_y + f.origin, null);
    }
    // Legend with values or shares, beside the pie.
    const lx = r.x + cols + 3;
    var ly = r.y + @divTrunc(rows - @as(i32, @intCast(@min(slices.len, 9))), 2);
    for (c.categories[0..@min(c.categories.len, 9)], 0..) |cat, i| {
        var buf: [32]u8 = undefined;
        const share = if (c.format == .percent)
            try std.fmt.allocPrint(f.a, "{d:.0}%", .{slices[i] / @max(c.total(), 1e-9) * 100})
        else
            try f.a.dupe(u8, ui.chart.formatCompact(&buf, slices[i]));
        _ = text(f, lx, ly, "■", lx + 1, style(f, f.theme.seriesColor(i), .{}));
        const after = text(f, lx + 2, ly, cat, r.x + r.w, style(f, f.theme.ink, .{}));
        _ = text(f, after + 1, ly, share, r.x + r.w, style(f, f.theme.muted, .{}));
        ly += 1;
    }
    return rows;
}
