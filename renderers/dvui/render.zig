//! Draws an evaluated OpenUI tree (the Intelligent UI library) with dvui: a native
//! desktop window with real fonts, rounded cards, anti-aliased charts, and native text
//! entry. Call `Renderer.draw` inside a dvui frame.
//!
//! The streaming guarantees match the terminal renderer: every widget's dvui id comes
//! from the element's stable key, so focus, text cursors, and open dropdowns survive
//! re-parses; chart values glide to new targets; new components fade in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dvui = @import("dvui");
const openui = @import("openui");
const ui = @import("openui-ui");
const Value = openui.value.Value;
const Element = openui.value.Element;
const Rgb = ui.color.Rgb;
const Theme = ui.color.Theme;
const props = ui.props;

pub const Renderer = struct {
    gpa: Allocator,
    rt: *openui.runtime.Runtime,
    theme: *const Theme = &Theme.dark,
    motion: ui.anim.Motion,
    /// Text buffers of text entries, by element key.
    buffers: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    /// Forms whose submit was attempted (their errors show), by key.
    submitted: std.StringHashMapUnmanaged(void) = .empty,
    /// Flashcards flipped and popovers open, by key.
    toggled: std.StringHashMapUnmanaged(void) = .empty,
    arena: std.heap.ArenaAllocator,
    /// The fade of the component being drawn (0 to 1).
    fade: f32 = 1,
    /// The background under the component being drawn.
    bg: Rgb,
    form: ?[]const u8 = null,
    /// Fields of the current form that fail their rules so far this frame.
    invalid_fields: usize = 0,
    /// Each revealed block's full height, measured on the previous frame, by key.
    heights: std.StringHashMapUnmanaged(f32) = .empty,

    pub fn init(gpa: Allocator, rt: *openui.runtime.Runtime) Renderer {
        return .{ .gpa = gpa, .rt = rt, .motion = .init(gpa), .arena = .init(gpa), .bg = Theme.dark.canvas };
    }

    pub fn deinit(r: *Renderer) void {
        var it = r.buffers.iterator();
        while (it.next()) |e| {
            r.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(r.gpa);
        }
        r.buffers.deinit(r.gpa);
        for ([_]*std.StringHashMapUnmanaged(void){ &r.submitted, &r.toggled }) |m| {
            var ki = m.keyIterator();
            while (ki.next()) |k| r.gpa.free(k.*);
            m.deinit(r.gpa);
        }
        var hi = r.heights.keyIterator();
        while (hi.next()) |k| r.gpa.free(k.*);
        r.heights.deinit(r.gpa);
        r.motion.deinit();
        r.arena.deinit();
    }

    /// True while something animates (the host keeps requesting frames).
    pub fn busy(r: *const Renderer) bool {
        return r.motion.busy();
    }

    /// Draws the current tree into the current dvui parent.
    pub fn draw(r: *Renderer, now_s: f64) !void {
        _ = r.arena.reset(.retain_capacity);
        r.motion.begin(now_s);
        defer r.motion.end();
        r.bg = r.theme.canvas;
        const root = (try r.rt.tree()) orelse {
            const pulse: f32 = @floatCast(0.5 + 0.5 * @sin(now_s * 4));
            dvui.labelNoFmt(@src(), "Waiting for the response…", .{}, .{ .color_text = r.color(Rgb.mix(r.theme.muted, r.theme.ink, pulse)), .font = r.font(15, false) });
            return;
        };
        try r.element(root, "", 0);
    }

    // ─── Helpers ────────────────────────────────────────────────────────────

    fn color(r: *const Renderer, c: Rgb) dvui.ColorOrGradient {
        const m = if (r.fade >= 1) c else Rgb.mix(r.bg, c, r.fade);
        return .{ .color = .{ .r = m.r, .g = m.g, .b = m.b, .a = 255 } };
    }

    fn rawColor(r: *const Renderer, c: Rgb) dvui.Color {
        return r.color(c).color;
    }

    fn font(_: *const Renderer, size: f32, bold: bool) dvui.Font {
        var f = dvui.Font.theme(.body).withSize(size);
        if (bold) f = f.withWeight(.bold);
        return f;
    }

    fn id(key: []const u8) usize {
        return @truncate(std.hash.Wyhash.hash(0, key));
    }

    fn colorProp(r: *const Renderer, e: *const Element, name: []const u8, default: Rgb) Rgb {
        const s = props.string(e, name) orelse return default;
        return r.theme.parse(s) orelse default;
    }

    fn accent(r: *const Renderer, name: []const u8) Rgb {
        return r.theme.token(name) orelse r.theme.primary;
    }

    fn boundValue(r: *Renderer, e: *const Element, name: []const u8) Value {
        return switch (props.get(e, name)) {
            .binding => |b| r.rt.bindingValue(b),
            else => |v| v,
        };
    }

    fn binding(e: *const Element, name: []const u8) ?openui.value.Binding {
        return switch (props.get(e, name)) {
            .binding => |b| b,
            else => null,
        };
    }

    fn toggle(r: *Renderer, key: []const u8) !void {
        if (r.toggled.fetchRemove(key)) |kv| {
            r.gpa.free(kv.key);
        } else try r.toggled.put(r.gpa, try r.gpa.dupe(u8, key), {});
    }

    // ─── Dispatch ───────────────────────────────────────────────────────────

    fn value(r: *Renderer, v: Value, key: []const u8, index: usize) anyerror!void {
        switch (v) {
            .element => |e| try r.element(e, key, index),
            .string => |s| try r.richText(.{ .string = s }, 15, r.theme.ink, false, key),
            .number, .boolean => try r.richText(v, 15, r.theme.ink, false, key),
            else => {},
        }
    }

    pub fn element(r: *Renderer, e: *Element, parent: []const u8, index: usize) anyerror!void {
        var kbuf: [256]u8 = undefined;
        const key = try r.arena.allocator().dupe(u8, props.key(&kbuf, parent, e, index));
        const saved_fade = r.fade;
        defer r.fade = saved_fade;
        r.fade = @min(r.fade, @as(f32, @floatCast(r.motion.appear(key, 0.3))));

        const T = enum { Col, Row, Box, Grid, Card, Carousel, Popover, Divider, Spacer, Title, Text, Caption, Label, Badge, Link, List, ListItem, Markdown, Quote, Code, Math, Button, IconButton, Pressable, Input, TextArea, Select, SegmentedControl, Slider, Checkbox, RadioGroup, DatePicker, Timer, Form, Image, Icon, Table, Chart, Flashcard, Celebration, Svg };
        const t = std.meta.stringToEnum(T, e.type_name) orelse {
            if (props.get(e, "children") == .array) try r.stack(e, key, 10);
            return;
        };
        switch (t) {
            .Col => try r.stack(e, key, props.numberOr(e, "gap", 14)),
            .Row => try r.row(e, key),
            .Box => try r.boxEl(e, key),
            .Grid => try r.grid(e, key),
            .Card => try r.card(e, key),
            .Carousel => try r.row(e, key),
            .Popover => try r.popover(e, key),
            .Divider => _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 6, .h = 6 }, .color_fill = r.color(r.theme.border), .id_extra = id(key) }),
            .Spacer => _ = dvui.spacer(@src(), .{ .expand = .horizontal, .id_extra = id(key) }),
            .Title => try r.title(e, key),
            .Text => {
                const size: f32 = switch (props.choice(enum { xs, sm, md, lg }, e, "size", .md)) {
                    .xs => 12,
                    .sm => 13.5,
                    .md => 15,
                    .lg => 18,
                };
                const fg = r.colorProp(e, "color", if (size < 15) r.theme.secondary else r.theme.ink);
                try r.richText(props.get(e, "text"), size, fg, !std.mem.eql(u8, props.stringOr(e, "weight", "normal"), "normal"), key);
            },
            .Caption => try r.richText(props.get(e, "text"), 12.5, r.colorProp(e, "color", r.theme.muted), false, key),
            .Label => try r.richText(props.get(e, "text"), 13, r.theme.secondary, true, key),
            .Badge => r.badge(props.stringOr(e, "text", ""), props.stringOr(e, "color", "neutral"), props.string(e, "icon"), key),
            .Link => try r.richText(.{ .string = try std.fmt.allocPrint(r.arena.allocator(), "[{s}]({s})", .{ props.stringOr(e, "text", ""), props.stringOr(e, "url", "") }) }, 15, r.theme.ink, false, key),
            .Icon => dvui.labelNoFmt(@src(), ui.icons.glyph(props.stringOr(e, "name", "")), .{}, .{ .color_text = r.color(r.colorProp(e, "color", r.theme.ink)), .id_extra = id(key) }),
            .Math => dvui.labelNoFmt(@src(), props.stringOr(e, "tex", ""), .{}, .{ .font = dvui.Font.theme(.mono), .color_text = r.color(r.theme.ink), .id_extra = id(key) }),
            .List => try r.list(e, key),
            .ListItem => try r.listItem(e, key, "•"),
            .Markdown => try r.markdown(props.stringOr(e, "text", ""), key),
            .Quote => try r.quote(e, key),
            .Code => r.code(props.stringOr(e, "code", ""), key),
            .Button, .IconButton => try r.button(e, key),
            .Pressable => try r.pressable(e, key),
            .Input, .DatePicker => try r.input(e, key, false),
            .TextArea => try r.input(e, key, true),
            .Select => try r.select(e, key),
            .SegmentedControl, .RadioGroup => try r.choices(e, key, t == .RadioGroup),
            .Slider => try r.slider(e, key),
            .Checkbox => try r.checkbox(e, key),
            .Timer => try r.timer(e, key),
            .Form => {
                const saved = r.form;
                const saved_invalid = r.invalid_fields;
                r.form = key;
                r.invalid_fields = 0;
                defer {
                    r.form = saved;
                    r.invalid_fields = saved_invalid;
                }
                try r.stack(e, key, 12);
            },
            .Image => r.image(e, key),
            .Table => try r.table(e, key),
            .Chart => try r.chart(e, key),
            .Flashcard => try r.flashcard(e, key),
            .Celebration => {},
            .Svg => r.badge("drawing", "neutral", null, key),
        }
    }

    // ─── Layout ─────────────────────────────────────────────────────────────

    fn stack(r: *Renderer, e: *Element, key: []const u8, gap: f64) !void {
        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        var first = true;
        for (props.list(e, "children"), 0..) |child, i| {
            if (child == .null) continue;
            if (child == .element and std.mem.eql(u8, child.element.type_name, "Spacer")) continue;
            try r.reveal(child, key, i, if (first) 0 else @floatCast(gap));
            first = false;
        }
    }

    /// Draws a block so that it unfolds instead of popping in. The block is laid out in
    /// an inner box at its full measured height; the outer box shows only an animated
    /// height that eases toward it, clipped, so a growing block (a list gaining items, a
    /// chart arriving) reveals downward and everything below glides instead of jumping.
    /// A new block also slides up a few pixels while it fades in.
    fn reveal(r: *Renderer, child: Value, key: []const u8, index: usize, gap: f32) !void {
        const a = r.arena.allocator();
        const child_key = try std.fmt.allocPrint(a, "{s}/{d}", .{ key, index });
        // The block's full height, measured last frame (unknown on its first frame).
        const natural = r.heights.get(child_key);
        const target = if (natural) |h| h + gap else 0;
        const shown: f32 = @floatCast(r.motion.value(try std.fmt.allocPrint(a, "{s}#h", .{child_key}), target, 0));
        var outer = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = shown },
            .max_size_content = .height(shown),
            .id_extra = id(child_key),
        });
        defer outer.deinit();

        const prev_clip = dvui.clip(outer.data().contentRectScale().r);
        defer dvui.clipSet(prev_clip);
        const enter: f32 = @floatCast(r.motion.appear(try std.fmt.allocPrint(a, "{s}#in", .{child_key}), 0.45));
        var inner = dvui.box(@src(), .{}, .{
            .rect = .{ .x = 0, .y = gap + (1 - enter) * 14, .w = outer.data().contentRect().w, .h = (natural orelse 0) + 4000 },
            .id_extra = id(child_key) +% 1,
        });
        // A plain box around the block measures it: labels and text layouts placed
        // directly in a fixed-rect box do not report their size.
        var measure = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(child_key) +% 2 });
        const measure_id = measure.data().id;
        try r.value(child, key, index);
        measure.deinit();
        inner.deinit();
        // dvui settles a widget's size in its deinit and keeps it for the next frame.
        const measured = if (dvui.minSizeGet(measure_id)) |sz| sz.h else 0;
        const gop = try r.heights.getOrPut(r.gpa, child_key);
        if (!gop.found_existing) gop.key_ptr.* = try r.gpa.dupe(u8, child_key);
        gop.value_ptr.* = measured;
    }

    fn row(r: *Renderer, e: *Element, key: []const u8) !void {
        const gap: f32 = @floatCast(props.numberOr(e, "gap", 12));
        var box = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        for (props.list(e, "children"), 0..) |child, i| {
            if (child == .null) continue;
            if (child == .element and std.mem.eql(u8, child.element.type_name, "Spacer")) {
                _ = dvui.spacer(@src(), .{ .expand = .horizontal, .id_extra = id(key) +% i });
                continue;
            }
            // Compact items keep their natural width; blocks (a Col, a Card, text) share
            // the rest of the row instead of collapsing to nothing.
            const compact = child != .element or for ([_][]const u8{ "Badge", "Button", "IconButton", "Icon", "Link", "Caption", "Label", "Title" }) |t| {
                if (std.mem.eql(u8, child.element.type_name, t)) break true;
            } else false;
            var cell = dvui.box(@src(), .{}, .{ .margin = .{ .w = gap }, .gravity_y = 0.5, .expand = if (compact) null else .horizontal, .id_extra = id(key) +% i });
            defer cell.deinit();
            try r.value(child, key, i);
        }
    }

    fn boxEl(r: *Renderer, e: *Element, key: []const u8) !void {
        const bg = if (props.string(e, "background")) |s| r.theme.parse(s) else null;
        const pad: f32 = @floatCast(props.numberOr(e, "padding", 0));
        var box = dvui.box(@src(), .{ .dir = if (std.mem.eql(u8, props.stringOr(e, "direction", "col"), "row")) .horizontal else .vertical }, .{
            .expand = .horizontal,
            .background = bg != null,
            .color_fill = if (bg) |b| r.color(b) else null,
            .border = if (props.boolean(e, "border")) dvui.Rect.all(1) else null,
            .color_border = r.color(r.theme.border),
            .corners = dvui.CornerRect.all(8),
            .padding = dvui.Rect.all(pad),
            .id_extra = id(key),
        });
        defer box.deinit();
        const saved = r.bg;
        defer r.bg = saved;
        if (bg) |b| r.bg = b;
        for (props.list(e, "children"), 0..) |child, i| try r.value(child, key, i);
    }

    fn grid(r: *Renderer, e: *Element, key: []const u8) !void {
        const columns: usize = @intFromFloat(std.math.clamp(props.numberOr(e, "columns", 2), 1, 12));
        const items = props.list(e, "children");
        var outer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .id_extra = id(key) });
        defer outer.deinit();
        var i: usize = 0;
        while (i < items.len) : (i += columns) {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .expand = .horizontal, .margin = .{ .h = 12 }, .id_extra = id(key) +% i });
            defer line.deinit();
            for (0..columns) |c| {
                var cell = dvui.box(@src(), .{}, .{ .expand = .both, .margin = .{ .w = if (c + 1 < columns) 12 else 0 }, .id_extra = id(key) +% i +% c +% 1 });
                defer cell.deinit();
                if (i + c < items.len) try r.value(items[i + c], key, i + c);
            }
        }
    }

    fn card(r: *Renderer, e: *Element, key: []const u8) !void {
        const soft = std.mem.eql(u8, props.stringOr(e, "variant", "outline"), "soft");
        const fill = if (soft) r.theme.surface_soft else r.theme.surface;
        var box = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = r.color(fill),
            .border = if (soft) null else dvui.Rect.all(1),
            .color_border = r.color(r.theme.border),
            .corners = dvui.CornerRect.all(16),
            .padding = dvui.Rect.all(@floatCast(props.numberOr(e, "padding", 20))),
            .box_shadow = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 90 }, .offset = .{ .x = 0, .y = 6 }, .fade = 18, .shrink = 2 },
            .id_extra = id(key),
        });
        defer box.deinit();
        const saved = r.bg;
        defer r.bg = saved;
        r.bg = fill;
        try r.stack(e, key, props.numberOr(e, "gap", 10));
    }

    fn popover(r: *Renderer, e: *Element, key: []const u8) !void {
        const open = r.toggled.contains(key);
        var trigger_text: []const u8 = "details";
        if (props.get(e, "trigger") == .string) trigger_text = props.get(e, "trigger").string;
        const label = try std.fmt.allocPrint(r.arena.allocator(), "{s} {s}", .{ trigger_text, if (open) "▴" else "▾" });
        if (dvui.button(@src(), label, .{ .draw_focus = true }, .{ .color_text = r.color(r.theme.info), .background = false, .id_extra = id(key) })) try r.toggle(key);
        if (!open) return;
        var box = dvui.box(@src(), .{}, .{ .background = true, .color_fill = r.color(r.theme.surface), .border = dvui.Rect.all(1), .color_border = r.color(r.theme.primary), .corners = dvui.CornerRect.all(10), .padding = dvui.Rect.all(12), .id_extra = id(key) +% 1 });
        defer box.deinit();
        const content = props.get(e, "content");
        switch (content) {
            .array => |items| for (items, 0..) |item, i| try r.value(item, key, i),
            else => try r.value(content, key, 0),
        }
    }

    // ─── Text ───────────────────────────────────────────────────────────────

    fn title(r: *Renderer, e: *Element, key: []const u8) !void {
        const size: f32 = switch (props.choice(enum { sm, md, lg, xl, @"2xl", @"3xl" }, e, "size", .md)) {
            .sm => 14,
            .md => 18,
            .lg => 22,
            .xl => 26,
            .@"2xl" => 30,
            .@"3xl" => 40,
        };
        const fg = r.colorProp(e, "color", if (size == 14) r.theme.secondary else r.theme.ink);
        var text = props.stringOr(e, "text", "");
        // Big numbers count up to their value.
        if (size >= 30) text = try r.countUp(text, key);
        if (size >= 30) {
            // A big number stays on one line.
            dvui.labelNoFmt(@src(), text, .{}, .{ .font = r.font(size, true), .color_text = r.color(fg), .padding = .{}, .id_extra = id(key) });
            return;
        }
        // A heading wraps instead of forcing its full width onto the layout.
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .background = false, .padding = .{}, .id_extra = id(key) });
        tl.addText(text, .{ .font = r.font(size, true), .color_text = r.color(fg) });
        tl.deinit();
    }

    /// `$12.4k` shown partway to its value: the first number in a text eases up from 0,
    /// keeping its prefix, suffix, and decimals.
    fn countUp(r: *Renderer, text: []const u8, key: []const u8) ![]const u8 {
        var start: usize = 0;
        while (start < text.len and !std.ascii.isDigit(text[start])) start += 1;
        if (start == text.len) return text;
        var end = start;
        var decimals: usize = 0;
        var dot = false;
        while (end < text.len and (std.ascii.isDigit(text[end]) or (text[end] == '.' and !dot and end + 1 < text.len and std.ascii.isDigit(text[end + 1])) or text[end] == ',')) : (end += 1) {
            if (text[end] == '.') dot = true else if (dot and text[end] != ',') decimals += 1;
        }
        const a = r.arena.allocator();
        var digits: std.ArrayList(u8) = .empty;
        for (text[start..end]) |ch| if (ch != ',') try digits.append(a, ch);
        const target = std.fmt.parseFloat(f64, digits.items) catch return text;
        const v = r.motion.value(try std.fmt.allocPrint(a, "{s}#count", .{key}), target, 0);
        const shown = switch (decimals) {
            0 => try std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(@round(v)))}),
            1 => try std.fmt.allocPrint(a, "{d:.1}", .{v}),
            else => try std.fmt.allocPrint(a, "{d:.2}", .{v}),
        };
        return std.mem.concat(a, u8, &.{ text[0..start], shown, text[end..] });
    }

    /// Text with inline Markdown, or a list mixing strings and inline components.
    fn richText(r: *Renderer, v: Value, size: f32, fg: Rgb, bold: bool, key: []const u8) !void {
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .background = false, .padding = .{}, .id_extra = id(key) });
        defer tl.deinit();
        const a = r.arena.allocator();
        const add = struct {
            fn md(self: *Renderer, layout: *dvui.TextLayoutWidget, s: []const u8, sz: f32, c: Rgb, b: bool) !void {
                for (try ui.markdown.spans(self.arena.allocator(), s)) |span| {
                    var f = self.font(sz, b or span.style.bold);
                    if (span.style.code) f = dvui.Font.theme(.mono).withSize(sz - 1);
                    if (span.style.italic) f.style = .italic;
                    const color_ = if (span.style.link) self.theme.info else if (span.style.code) self.theme.warning else c;
                    layout.addText(span.text, .{ .font = f, .color_text = self.color(color_) });
                }
            }
        }.md;
        switch (v) {
            .string => |s| try add(r, tl, s, size, fg, bold),
            .array => |items| for (items) |item| switch (item) {
                .string => |s| try add(r, tl, s, size, fg, bold),
                .element => |el| {
                    const text = if (std.mem.eql(u8, el.type_name, "Icon"))
                        ui.icons.glyph(props.stringOr(el, "name", ""))
                    else if (std.mem.eql(u8, el.type_name, "Badge"))
                        try std.fmt.allocPrint(a, " {s} ", .{props.stringOr(el, "text", "")})
                    else
                        props.stringOr(el, "text", "");
                    const c = if (std.mem.eql(u8, el.type_name, "Badge")) r.accent(props.stringOr(el, "color", "neutral")) else fg;
                    tl.addText(text, .{ .font = r.font(size, bold), .color_text = r.color(c) });
                },
                else => tl.addText(props.display(item, a), .{ .font = r.font(size, bold), .color_text = r.color(fg) }),
            },
            else => tl.addText(props.display(v, a), .{ .font = r.font(size, bold), .color_text = r.color(fg) }),
        }
    }

    fn badge(r: *Renderer, text: []const u8, tone: []const u8, icon: ?[]const u8, key: []const u8) void {
        const c = r.accent(tone);
        var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .background = true,
            .color_fill = r.color(Rgb.mix(r.bg, c, 0.2)),
            .corners = dvui.CornerRect.all(100),
            .padding = .{ .x = 9, .y = 2, .w = 9, .h = 2 },
            .gravity_y = 0.5,
            .id_extra = id(key),
        });
        defer box.deinit();
        _ = icon; // the bundled font has no symbol glyphs; the label carries the meaning
        const shown = text;
        dvui.labelNoFmt(@src(), shown, .{}, .{ .font = r.font(12.5, true), .color_text = r.color(c), .padding = .{}, .id_extra = id(key) });
    }

    fn list(r: *Renderer, e: *Element, key: []const u8) !void {
        const marker = props.stringOr(e, "marker", "bullet");
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        for (props.list(e, "items"), 0..) |item, i| {
            const m = if (props.boolean(e, "timeline"))
                "●"
            else if (std.mem.eql(u8, marker, "number"))
                try std.fmt.allocPrint(r.arena.allocator(), "{d}.", .{i + 1})
            else if (std.mem.eql(u8, marker, "none")) "" else "•";
            switch (item) {
                .element => |el| try r.listItem(el, try std.fmt.allocPrint(r.arena.allocator(), "{s}/{d}", .{ key, i }), m),
                else => {
                    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = id(key) +% i });
                    defer line.deinit();
                    dvui.labelNoFmt(@src(), m, .{}, .{ .color_text = r.color(r.theme.primary), .min_size_content = .{ .w = 18 }, .id_extra = id(key) +% i });
                    try r.richText(item, 15, r.theme.ink, false, try std.fmt.allocPrint(r.arena.allocator(), "{s}/{d}", .{ key, i }));
                },
            }
        }
    }

    fn listItem(r: *Renderer, e: *Element, key: []const u8, marker: []const u8) !void {
        var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 4 }, .id_extra = id(key) });
        defer line.deinit();
        dvui.labelNoFmt(@src(), props.string(e, "marker") orelse marker, .{}, .{ .color_text = r.color(r.theme.primary), .min_size_content = .{ .w = 18 }, .id_extra = id(key) });
        var col = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) +% 1 });
        defer col.deinit();
        try r.richText(props.get(e, "title"), 15, r.theme.ink, props.get(e, "description") != .null, key);
        if (props.string(e, "description")) |d| try r.richText(.{ .string = d }, 13.5, r.theme.secondary, false, try std.fmt.allocPrint(r.arena.allocator(), "{s}#d", .{key}));
        for (props.list(e, "children"), 0..) |child, i| try r.value(child, key, i);
    }

    fn markdown(r: *Renderer, text: []const u8, key: []const u8) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        for (try ui.markdown.blocks(r.arena.allocator(), text), 0..) |b, i| {
            const k = try std.fmt.allocPrint(r.arena.allocator(), "{s}/{d}", .{ key, i });
            switch (b.kind) {
                .heading => try r.richText(.{ .string = b.text }, @as(f32, 24) - @as(f32, @floatFromInt(b.level)) * 2, r.theme.ink, true, k),
                .paragraph => try r.richText(.{ .string = b.text }, 15, r.theme.ink, false, k),
                .bullet, .number => {
                    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = id(k) });
                    defer line.deinit();
                    dvui.labelNoFmt(@src(), if (b.kind == .bullet) "•" else "›", .{}, .{ .color_text = r.color(r.theme.primary), .min_size_content = .{ .w = 18 + @as(f32, @floatFromInt(b.level)) * 14 }, .id_extra = id(k) });
                    try r.richText(.{ .string = b.text }, 15, r.theme.ink, false, k);
                },
                .quote => try r.richText(.{ .string = b.text }, 15, r.theme.secondary, false, k),
                .code => r.code(b.text, k),
                .rule => _ = dvui.separator(@src(), .{ .expand = .horizontal, .id_extra = id(k) }),
            }
        }
    }

    fn quote(r: *Renderer, e: *Element, key: []const u8) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .border = .{ .x = 3 }, .color_border = r.color(r.theme.primary), .padding = .{ .x = 12, .y = 4, .h = 4 }, .id_extra = id(key) });
        defer box.deinit();
        try r.richText(props.get(e, "text"), 16, r.theme.ink, false, key);
        if (props.string(e, "cite")) |c| dvui.labelNoFmt(@src(), try std.fmt.allocPrint(r.arena.allocator(), "— {s}", .{c}), .{}, .{ .color_text = r.color(r.theme.muted), .id_extra = id(key) });
    }

    fn code(r: *Renderer, src: []const u8, key: []const u8) void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .background = true, .color_fill = r.color(r.theme.surface_soft), .corners = dvui.CornerRect.all(8), .padding = dvui.Rect.all(12), .id_extra = id(key) });
        defer box.deinit();
        dvui.labelNoFmt(@src(), src, .{}, .{ .font = dvui.Font.theme(.mono), .color_text = r.color(r.theme.ink), .id_extra = id(key) });
    }

    fn image(r: *Renderer, e: *Element, key: []const u8) void {
        const ratio: f32 = @floatCast(std.math.clamp(props.numberOr(e, "aspectRatio", 1.5), 0.2, 5));
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = 320 / ratio }, .background = true, .color_fill = r.color(r.theme.surface_soft), .corners = dvui.CornerRect.all(10), .id_extra = id(key) });
        defer box.deinit();
        dvui.labelNoFmt(@src(), props.stringOr(e, "alt", "image"), .{}, .{ .gravity_x = 0.5, .gravity_y = 0.5, .color_text = r.color(r.theme.muted), .id_extra = id(key) });
    }

    // ─── Inputs ─────────────────────────────────────────────────────────────

    fn button(r: *Renderer, e: *Element, key: []const u8) !void {
        const icon_only = std.mem.eql(u8, e.type_name, "IconButton");
        const variant = props.stringOr(e, "variant", if (icon_only) "outline" else "solid");
        const c = r.accent(props.stringOr(e, "color", "primary"));
        const solid = std.mem.eql(u8, variant, "solid");
        const disabled = props.boolean(e, "disabled") or r.rt.streaming;
        // The bundled font has no symbol glyphs: icon buttons show their label.
        const label = if (icon_only) props.stringOr(e, "label", props.stringOr(e, "icon", "•")) else props.stringOr(e, "label", "");
        const fill = if (solid) c else if (std.mem.eql(u8, variant, "soft")) Rgb.mix(r.bg, c, 0.18) else r.bg;
        const clicked = dvui.button(@src(), label, .{}, .{
            .color_fill = r.color(if (disabled) r.theme.surface_soft else fill),
            .color_fill_hover = r.color(Rgb.mix(fill, r.theme.ink, 0.12)),
            .color_text = r.color(if (disabled) r.theme.muted else if (solid) r.theme.primary_ink else c),
            .border = if (std.mem.eql(u8, variant, "outline")) dvui.Rect.all(1) else dvui.Rect.all(0),
            .color_border = r.color(r.theme.border),
            .corners = dvui.CornerRect.all(8),
            .padding = .{ .x = 14, .y = 7, .w = 14, .h = 7 },
            .font = r.font(14, true),
            .expand = if (props.boolean(e, "block")) .horizontal else null,
            .id_extra = id(key),
        });
        if (clicked and !disabled) try r.press(e);
    }

    /// Runs a button's action; inside a Form, only when every field passes its rules.
    fn press(r: *Renderer, e: *Element) !void {
        if (r.form) |form_key| if (!r.formValid(form_key)) {
            if (!r.submitted.contains(form_key)) try r.submitted.put(r.gpa, try r.gpa.dupe(u8, form_key), {});
            return;
        };
        try r.rt.triggerAction(props.stringOr(e, "label", ""), null, props.get(e, "action"));
    }

    /// Every field of the form is drawn before its buttons, so the count of invalid
    /// fields in the current form is complete when a button is pressed.
    fn formValid(r: *Renderer, form_key: []const u8) bool {
        _ = form_key;
        return r.invalid_fields == 0;
    }

    fn fieldError(r: *Renderer, e: *const Element, value_name: []const u8) !?[]const u8 {
        const form_key = r.form orelse return null;
        const rules = try openui.rules.parse(r.arena.allocator(), props.get(e, "rules"));
        const msg = try openui.rules.validate(r.arena.allocator(), r.boundValue(e, value_name), rules);
        if (msg != null) r.invalid_fields += 1;
        return if (r.submitted.contains(form_key)) msg else null;
    }

    fn fieldLabel(r: *Renderer, e: *const Element, key: []const u8) void {
        if (props.string(e, "label")) |l| dvui.labelNoFmt(@src(), l, .{}, .{ .font = r.font(13, true), .color_text = r.color(r.theme.secondary), .padding = .{ .h = 4 }, .id_extra = id(key) +% 7 });
    }

    fn errorLine(r: *Renderer, msg: ?[]const u8, key: []const u8) void {
        if (msg) |m| dvui.labelNoFmt(@src(), m, .{}, .{ .font = r.font(12.5, false), .color_text = r.color(r.theme.danger), .id_extra = id(key) +% 9 });
    }

    fn input(r: *Renderer, e: *Element, key: []const u8, multiline: bool) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        r.fieldLabel(e, key);
        const gop = try r.buffers.getOrPut(r.gpa, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try r.gpa.dupe(u8, key);
            gop.value_ptr.* = .empty;
        }
        const buf = gop.value_ptr;
        // The runtime holds the value: show it unless the user is typing here.
        const current = props.display(r.boundValue(e, "value"), r.arena.allocator());
        var te = dvui.textEntry(@src(), .{
            .text = .{ .array_list = .{ .backing = buf, .allocator = r.gpa } },
            .placeholder = props.string(e, "placeholder"),
            .multiline = multiline,
        }, .{
            .expand = .horizontal,
            .min_size_content = if (multiline) .{ .h = 22 * @as(f32, @floatCast(props.numberOr(e, "rows", 3))) } else null,
            .background = true,
            .color_fill = r.color(r.theme.surface_soft),
            .color_text = r.color(r.theme.ink),
            .color_border = r.color(r.theme.border),
            .corners = dvui.CornerRect.all(8),
            .id_extra = id(key),
        });
        if (!std.mem.eql(u8, buf.items, current) and !te.text_changed and dvui.focusedWidgetId() != te.data().id) {
            te.textSet(current, false);
        }
        const changed = te.text_changed;
        te.deinit();
        if (changed) if (binding(e, "value")) |b| {
            if (std.mem.eql(u8, props.stringOr(e, "type", "text"), "number")) {
                const x = openui.ecma.stringToNumber(buf.items);
                try r.rt.setBinding(b, if (buf.items.len == 0) .null else if (std.math.isNan(x)) .{ .string = buf.items } else .{ .number = x });
            } else try r.rt.setBinding(b, .{ .string = buf.items });
        };
        r.errorLine(try r.fieldError(e, "value"), key);
    }

    const Option = struct { value: []const u8, label: []const u8 };

    fn options(r: *Renderer, e: *const Element) ![]const Option {
        var out: std.ArrayList(Option) = .empty;
        for (props.list(e, "options")) |o| switch (o) {
            .string => |s| try out.append(r.arena.allocator(), .{ .value = s, .label = s }),
            .object => {
                const v = props.display(o.get("value") orelse .null, r.arena.allocator());
                try out.append(r.arena.allocator(), .{ .value = v, .label = if (o.get("label")) |l| props.display(l, r.arena.allocator()) else v });
            },
            else => {},
        };
        return out.items;
    }

    fn selected(r: *Renderer, e: *const Element, opts: []const Option) ?usize {
        const v = r.boundValue(e, "value");
        if (v != .string) return null;
        for (opts, 0..) |o, i| if (std.mem.eql(u8, o.value, v.string)) return i;
        return null;
    }

    fn select(r: *Renderer, e: *Element, key: []const u8) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        r.fieldLabel(e, key);
        const opts = try r.options(e);
        const labels = try r.arena.allocator().alloc([]const u8, opts.len);
        for (opts, labels) |o, *l| l.* = o.label;
        var choice: ?usize = r.selected(e, opts);
        if (dvui.dropdown(@src(), labels, .{ .choice_nullable = &choice }, .{ .placeholder = props.string(e, "placeholder") orelse "Select…" }, .{ .expand = .horizontal, .color_fill = r.color(r.theme.surface_soft), .color_text = r.color(r.theme.ink), .corners = dvui.CornerRect.all(8), .id_extra = id(key) })) {
            if (choice) |c| if (binding(e, "value")) |b| try r.rt.setBinding(b, .{ .string = opts[c].value });
        }
        r.errorLine(try r.fieldError(e, "value"), key);
    }

    fn choices(r: *Renderer, e: *Element, key: []const u8, radio_style: bool) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        r.fieldLabel(e, key);
        const opts = try r.options(e);
        const current = r.selected(e, opts);
        var line = dvui.box(@src(), .{ .dir = if (radio_style and !std.mem.eql(u8, props.stringOr(e, "variant", "list"), "pills")) .vertical else .horizontal }, .{ .expand = .horizontal, .id_extra = id(key) +% 1 });
        defer line.deinit();
        for (opts, 0..) |o, i| {
            const on = current == i;
            const clicked = if (radio_style)
                dvui.radio(@src(), on, o.label, .{ .color_text = r.color(r.theme.ink), .id_extra = id(key) +% i +% 2 })
            else
                dvui.button(@src(), o.label, .{}, .{
                    .color_fill = r.color(if (on) r.theme.primary else r.theme.surface_soft),
                    .color_text = r.color(if (on) r.theme.primary_ink else r.theme.secondary),
                    .corners = dvui.CornerRect.all(8),
                    .margin = .{ .w = 4 },
                    .font = r.font(13.5, on),
                    .id_extra = id(key) +% i +% 2,
                });
            if (clicked) if (binding(e, "value")) |b| try r.rt.setBinding(b, .{ .string = o.value });
        }
    }

    fn slider(r: *Renderer, e: *Element, key: []const u8) !void {
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        const lo = props.numberOr(e, "min", 0);
        const hi = props.numberOr(e, "max", 100);
        const step = props.numberOr(e, "step", 1);
        const v = std.math.clamp(r.boundValue(e, "value").toNumber(), lo, hi);
        {
            var head = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = id(key) +% 1 });
            defer head.deinit();
            if (props.string(e, "label")) |l| dvui.labelNoFmt(@src(), l, .{}, .{ .font = r.font(13, true), .color_text = r.color(r.theme.secondary), .id_extra = id(key) });
            _ = dvui.spacer(@src(), .{ .expand = .horizontal, .id_extra = id(key) });
            var nbuf: [32]u8 = undefined;
            const shown = try std.fmt.allocPrint(r.arena.allocator(), "{s}{s}", .{ openui.ecma.numberToString(&nbuf, v), props.stringOr(e, "unit", "") });
            dvui.labelNoFmt(@src(), shown, .{}, .{ .font = r.font(14, true), .color_text = r.color(r.theme.primary), .id_extra = id(key) +% 2 });
        }
        var fraction: f32 = @floatCast(if (hi > lo) (v - lo) / (hi - lo) else 0);
        if (dvui.slider(@src(), .{ .fraction = &fraction, .color_bar = r.rawColor(r.theme.primary) }, .{ .expand = .horizontal, .id_extra = id(key) +% 3 })) {
            if (binding(e, "value")) |b| {
                const raw = lo + @as(f64, fraction) * (hi - lo);
                try r.rt.setBinding(b, .{ .number = std.math.clamp(@round(raw / step) * step, lo, hi) });
            }
        }
    }

    fn checkbox(r: *Renderer, e: *Element, key: []const u8) !void {
        var on = r.boundValue(e, "checked").truthy();
        if (dvui.checkbox(@src(), &on, props.stringOr(e, "label", ""), .{ .color_text = r.color(r.theme.ink), .id_extra = id(key) })) {
            if (binding(e, "checked")) |b| try r.rt.setBinding(b, .{ .boolean = on });
        }
        _ = try r.fieldError(e, "checked");
    }

    fn timer(r: *Renderer, e: *Element, key: []const u8) !void {
        const seconds: i64 = @intFromFloat(@max(0, r.boundValue(e, "seconds").toNumber()));
        var box = dvui.box(@src(), .{}, .{ .id_extra = id(key) });
        defer box.deinit();
        if (props.string(e, "label")) |l| dvui.labelNoFmt(@src(), l, .{}, .{ .font = r.font(13, true), .color_text = r.color(r.theme.secondary), .id_extra = id(key) });
        const clock = try std.fmt.allocPrint(r.arena.allocator(), "{d:0>2}:{d:0>2}", .{ @divTrunc(seconds, 60), @mod(seconds, 60) });
        dvui.labelNoFmt(@src(), clock, .{}, .{ .font = dvui.Font.theme(.mono).withSize(40), .color_text = r.color(r.theme.ink), .id_extra = id(key) +% 1 });
    }

    fn pressable(r: *Renderer, e: *Element, key: []const u8) !void {
        var bw: dvui.ButtonWidget = undefined;
        bw.init(@src(), .{}, .{
            .expand = .horizontal,
            .background = true,
            .color_fill = r.color(r.theme.surface),
            .color_fill_hover = r.color(Rgb.mix(r.theme.surface, r.theme.primary, 0.08)),
            .border = dvui.Rect.all(1),
            .color_border = r.color(if (props.boolean(e, "selected")) r.theme.primary else r.theme.border),
            .corners = dvui.CornerRect.all(10),
            .padding = dvui.Rect.all(12),
            .id_extra = id(key),
        });
        bw.processEvents();
        bw.drawBackground();
        try r.stack(e, key, 8);
        const clicked = bw.clicked();
        bw.deinit();
        if (clicked) try r.press(e);
    }

    fn flashcard(r: *Renderer, e: *Element, key: []const u8) !void {
        const flipped = r.toggled.contains(key);
        var bw: dvui.ButtonWidget = undefined;
        const fill = if (flipped) Rgb.mix(r.theme.surface_soft, r.theme.primary, 0.15) else r.theme.surface_soft;
        bw.init(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = 120 }, .background = true, .color_fill = r.color(fill), .corners = dvui.CornerRect.all(14), .padding = dvui.Rect.all(18), .id_extra = id(key) });
        bw.processEvents();
        bw.drawBackground();
        const face = props.get(e, if (flipped) "back" else "front");
        switch (face) {
            .array => |items| for (items, 0..) |item, i| try r.value(item, key, i),
            else => try r.value(face, key, 0),
        }
        const clicked = bw.clicked();
        bw.deinit();
        if (clicked) try r.toggle(key);
    }

    // ─── Table ──────────────────────────────────────────────────────────────

    fn table(r: *Renderer, e: *Element, key: []const u8) !void {
        const columns = props.list(e, "columns");
        const rows = props.list(e, "rows");
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer box.deinit();
        {
            var head = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .expand = .horizontal, .padding = .{ .y = 6, .h = 6 }, .id_extra = id(key) +% 1 });
            defer head.deinit();
            for (columns, 0..) |c, i| dvui.labelNoFmt(@src(), props.display(c, r.arena.allocator()), .{}, .{ .expand = .horizontal, .font = r.font(13, true), .color_text = r.color(r.theme.secondary), .id_extra = id(key) +% i });
        }
        _ = dvui.separator(@src(), .{ .expand = .horizontal, .color_fill = r.color(r.theme.border), .id_extra = id(key) });
        for (rows, 0..) |rowv, ri| {
            if (rowv != .array) continue;
            var line = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{
                .expand = .horizontal,
                .background = ri % 2 == 1,
                .color_fill = r.color(Rgb.mix(r.bg, r.theme.surface_soft, 0.7)),
                .padding = .{ .y = 5, .h = 5 },
                .id_extra = id(key) +% (ri + 1) * 977,
            });
            defer line.deinit();
            for (0..columns.len) |ci| {
                const cell: Value = if (ci < rowv.array.len) rowv.array[ci] else .null;
                var cbox = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) +% (ri + 1) * 977 +% ci });
                defer cbox.deinit();
                if (cell == .element) {
                    try r.element(cell.element, key, (ri + 1) * 1000 + ci);
                } else {
                    var nbuf: [32]u8 = undefined;
                    const text = if (cell == .number) ui.chart.formatCompact(&nbuf, cell.number) else props.display(cell, r.arena.allocator());
                    dvui.labelNoFmt(@src(), text, .{}, .{ .gravity_x = if (cell == .number) 1 else 0, .color_text = r.color(r.theme.ink), .id_extra = id(key) +% ci });
                }
            }
        }
    }

    // ─── Chart ──────────────────────────────────────────────────────────────

    fn chart(r: *Renderer, e: *Element, key: []const u8) !void {
        const a = r.arena.allocator();
        const c = try ui.chart.read(a, e);
        const height: f32 = @floatCast(c.height orelse 220);
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = height + 44 }, .id_extra = id(key) });
        defer box.deinit();
        const rs = box.data().contentRectScale();
        const s = rs.s;
        if (c.categories.len == 0 or c.series.len == 0) return;
        const lifo = dvui.currentWindow().lifo();

        if (c.kind == .pie or c.kind == .donut) return r.pie(&c, rs, key);

        const range = c.range();
        const ticks = ui.chart.niceTicks(range.min, range.max, 4);
        const label_font = r.font(11.5, false);
        const axis_w: f32 = 42 * s;
        const plot: dvui.Rect.Physical = .{ .x = rs.r.x + axis_w, .y = rs.r.y + 6 * s, .w = rs.r.w - axis_w - 8 * s, .h = height * s };
        const span = ticks.max - ticks.min;
        const yOf = struct {
            fn f(p: dvui.Rect.Physical, v: f64, t: ui.chart.Ticks, sp: f64) f32 {
                return p.y + p.h - @as(f32, @floatCast((v - t.min) / sp)) * p.h;
            }
        }.f;
        // Grid lines and axis labels.
        for (0..ticks.count()) |i| {
            const tv = ticks.at(i);
            const y = yOf(plot, tv, ticks, span);
            var path: dvui.Path.Builder = .init(lifo);
            defer path.deinit();
            path.addPoint(.{ .x = plot.x, .y = y });
            path.addPoint(.{ .x = plot.x + plot.w, .y = y });
            dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1 * s, .color = r.color(Rgb.mix(r.bg, r.theme.border, 0.7)) });
            var nbuf: [32]u8 = undefined;
            const t = ui.chart.formatCompact(&nbuf, tv);
            const ts = label_font.textSize(t);
            dvui.renderText(.{ .font = label_font, .text = t, .rs = .{ .r = .{ .x = rs.r.x, .y = y - ts.h * s / 2, .w = axis_w - 8 * s, .h = ts.h * s }, .s = s }, .p = .{ .x = rs.r.x + axis_w - 8 * s - ts.w * s, .y = y - ts.h * s / 2 }, .color = r.rawColor(r.theme.muted) }) catch {};
        }
        const n = c.categories.len;
        const xOf = struct {
            fn f(ch: *const ui.chart.Chart, p: dvui.Rect.Physical, i: usize) f32 {
                if (ch.kind == .bar) return p.x + (@as(f32, @floatFromInt(i)) + 0.5) * p.w / @as(f32, @floatFromInt(ch.categories.len));
                if (ch.categories.len <= 1) return p.x + p.w / 2;
                return p.x + @as(f32, @floatFromInt(i)) * p.w / @as(f32, @floatFromInt(ch.categories.len - 1));
            }
        }.f;
        if (c.kind == .bar) {
            const group_w = plot.w / @as(f32, @floatFromInt(n));
            const per: f32 = if (c.stacked) 1 else @floatFromInt(c.series.len);
            const bar_w = @min(group_w * 0.7 / per, 46 * s);
            for (0..n) |gi| {
                var base: f64 = 0;
                for (c.series, 0..) |sr, si| {
                    const v = r.motion.value(try std.fmt.allocPrint(a, "{s}#{d}.{d}", .{ key, si, gi }), sr.values[gi], 0);
                    const x0 = xOf(&c, plot, gi) - bar_w * per / 2 + (if (c.stacked) 0 else @as(f32, @floatFromInt(si)) * bar_w);
                    const y_top = yOf(plot, base + v, ticks, span);
                    const y_bot = yOf(plot, base, ticks, span);
                    if (c.stacked) base += v;
                    // Rounded at the top only, like a bar growing from the axis.
                    const round = dvui.CornerRect.Physical.round(4 * s);
                    const rounded_top: dvui.CornerRect.Physical = .{ .tl = round.tl, .tr = round.tr, .bl = .square, .br = .square };
                    var path: dvui.Path.Builder = .init(lifo);
                    defer path.deinit();
                    path.addRect(.{ .x = x0 + 1 * s, .y = @min(y_top, y_bot), .w = bar_w - 2 * s, .h = @abs(y_bot - y_top) }, rounded_top);
                    path.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(si)) });
                }
            }
        } else {
            const ys = try a.alloc([]f32, c.series.len);
            for (c.series, ys, 0..) |sr, *col, si| {
                col.* = try a.alloc(f32, n);
                for (0..n) |i| {
                    const v = r.motion.value(try std.fmt.allocPrint(a, "{s}#{d}.{d}", .{ key, si, i }), sr.values[i], 0);
                    col.*[i] = yOf(plot, v, ticks, span);
                }
            }
            // The plot draws itself in, left to right.
            const sweep: f32 = @floatCast(r.motion.appear(try std.fmt.allocPrint(a, "{s}#draw", .{key}), 1.2));
            const clip_prev = dvui.clip(.{ .x = plot.x - 6 * s, .y = rs.r.y, .w = (plot.w + 12 * s) * sweep, .h = rs.r.h });
            defer dvui.clipSet(clip_prev);
            if (c.kind == .area) {
                var si = c.series.len;
                while (si > 0) {
                    si -= 1;
                    var path: dvui.Path.Builder = .init(lifo);
                    defer path.deinit();
                    for (0..n) |i| path.addPoint(.{ .x = xOf(&c, plot, i), .y = ys[si][i] });
                    path.addPoint(.{ .x = xOf(&c, plot, n - 1), .y = plot.y + plot.h });
                    path.addPoint(.{ .x = xOf(&c, plot, 0), .y = plot.y + plot.h });
                    const fill = r.rawColor(r.theme.seriesColor(si)).opacity(0.22);
                    dvui.Path.fill(&.{path.build()}, .{ .color = .{ .color = fill } });
                }
            }
            for (c.series, 0..) |_, si| {
                const col = r.color(r.theme.seriesColor(si));
                if (c.kind == .scatter) {
                    for (0..n) |i| {
                        var path: dvui.Path.Builder = .init(lifo);
                        defer path.deinit();
                        path.addArc(.{ .x = xOf(&c, plot, i), .y = ys[si][i] }, 4 * s, std.math.pi * 2, 0);
                        path.build().fillConvex(.{ .color = col });
                    }
                    continue;
                }
                var path: dvui.Path.Builder = .init(lifo);
                defer path.deinit();
                for (0..n) |i| path.addPoint(.{ .x = xOf(&c, plot, i), .y = ys[si][i] });
                dvui.Path.stroke(&.{path.build()}, .{ .thickness = 2.5 * s, .color = col, .endcap_style = .round });
            }
        }
        // Category labels, thinned out when they would collide.
        var next_free: f32 = 0;
        for (c.categories, 0..) |cat, i| {
            const ts = label_font.textSize(cat);
            const x = xOf(&c, plot, i) - ts.w * s / 2;
            if (x < next_free) continue;
            dvui.renderText(.{ .font = label_font, .text = cat, .rs = .{ .r = .{ .x = x, .y = plot.y + plot.h + 6 * s, .w = ts.w * s, .h = ts.h * s }, .s = s }, .color = r.rawColor(r.theme.muted) }) catch {};
            next_free = x + ts.w * s + 8 * s;
        }
        // Legend.
        if (c.series.len > 1) {
            var x = plot.x;
            const y = plot.y + plot.h + 24 * s;
            for (c.series, 0..) |sr, si| {
                var dot: dvui.Path.Builder = .init(lifo);
                defer dot.deinit();
                dot.addArc(.{ .x = x + 5 * s, .y = y + 7 * s }, 5 * s, std.math.pi * 2, 0);
                dot.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(si)) });
                const ts = label_font.textSize(sr.name);
                dvui.renderText(.{ .font = label_font, .text = sr.name, .rs = .{ .r = .{ .x = x + 14 * s, .y = y, .w = ts.w * s, .h = ts.h * s }, .s = s }, .color = r.rawColor(r.theme.secondary) }) catch {};
                x += (ts.w + 30) * s;
            }
        }
    }

    fn pie(r: *Renderer, c: *const ui.chart.Chart, rs: dvui.RectScale, key: []const u8) !void {
        const a = r.arena.allocator();
        const lifo = dvui.currentWindow().lifo();
        const s = rs.s;
        // Leave the right half for the legend.
        const radius = @min(@min(rs.r.h / 2 - 8 * s, 110 * s), rs.r.w * 0.24);
        const center: dvui.Point.Physical = .{ .x = rs.r.x + radius + 12 * s, .y = rs.r.y + rs.r.h / 2 };
        const slices = c.slices();
        var total: f64 = 0;
        const vals = try a.alloc(f64, slices.len);
        for (slices, vals, 0..) |v, *o, i| {
            o.* = @max(0, r.motion.value(try std.fmt.allocPrint(a, "{s}#0.{d}", .{ key, i }), v, 0));
            total += o.*;
        }
        if (total <= 0) return;
        var angle: f32 = -std.math.pi / 2.0;
        // The pie sweeps around once as it appears.
        const turn: f32 = @floatCast(r.motion.appear(try std.fmt.allocPrint(a, "{s}#draw", .{key}), 1.0));
        for (vals, 0..) |v, i| {
            const sweep: f32 = @as(f32, @floatCast(v / total * std.math.tau)) * turn;
            var path: dvui.Path.Builder = .init(lifo);
            defer path.deinit();
            path.addPoint(center);
            path.addArc(center, radius, angle + sweep, angle);
            path.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(i)) });
            angle += sweep;
        }
        if (c.kind == .donut) {
            var hole: dvui.Path.Builder = .init(lifo);
            defer hole.deinit();
            hole.addArc(center, radius * 0.58, std.math.pi * 2, 0);
            hole.build().fillConvex(.{ .color = r.color(r.bg) });
        }
        const font_ = r.font(13, false);
        var y = center.y - @as(f32, @floatFromInt(slices.len)) * 11 * s;
        for (c.categories, 0..) |cat, i| {
            var nbuf: [32]u8 = undefined;
            const share = if (c.format == .percent)
                try std.fmt.allocPrint(a, "{s}  {d:.0}%", .{ cat, slices[i] / @max(c.total(), 1e-9) * 100 })
            else
                try std.fmt.allocPrint(a, "{s}  {s}", .{ cat, ui.chart.formatCompact(&nbuf, slices[i]) });
            const x = center.x + radius + 30 * s;
            var dot: dvui.Path.Builder = .init(lifo);
            defer dot.deinit();
            dot.addArc(.{ .x = x, .y = y + 8 * s }, 5 * s, std.math.pi * 2, 0);
            dot.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(i)) });
            const ts = font_.textSize(share);
            dvui.renderText(.{ .font = font_, .text = share, .rs = .{ .r = .{ .x = x + 12 * s, .y = y, .w = ts.w * s, .h = ts.h * s }, .s = s }, .color = r.rawColor(r.theme.ink) }) catch {};
            y += 22 * s;
        }
    }
};
