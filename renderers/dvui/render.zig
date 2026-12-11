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
    /// A font family registered with dvui that has Nerd Font icons (for example
    /// "JetBrainsMono Nerd Font"). Without one, icons fall back to Unicode symbols.
    icon_family: ?[]const u8 = null,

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

    fn mono(_: *const Renderer, size: f32) dvui.Font {
        return dvui.Font.theme(.mono).withSize(size);
    }

    /// An icon as text in the font that has it: a Nerd Font glyph when the host
    /// registered one, else a Unicode symbol in the body font.
    fn iconGlyph(r: *Renderer, name: []const u8, size: f32) struct { text: []const u8, font: dvui.Font } {
        if (r.icon_family) |family| if (ui.icons.nerd(name)) |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            const text = r.arena.allocator().dupe(u8, buf[0..n]) catch "";
            return .{ .text = text, .font = dvui.Font.find(.{ .family = family, .size = size }) };
        };
        return .{ .text = ui.icons.glyph(name), .font = r.font(size, false) };
    }

    fn icon(r: *Renderer, name: []const u8, size: f32, c: Rgb, key: []const u8, salt: usize) void {
        const g = r.iconGlyph(name, size);
        dvui.labelNoFmt(@src(), g.text, .{}, .{ .font = g.font, .color_text = r.color(c), .padding = .{}, .gravity_y = 0.5, .id_extra = id(key) +% salt });
    }

    /// A vertical gradient from `top` to `bottom`, faded like `color`.
    fn vgradient(r: *const Renderer, top: Rgb, bottom: Rgb, stops: *[2]dvui.Gradient.Stop) dvui.ColorOrGradient {
        stops.* = .{ .{ .color = r.rawColor(top), .offset = 0 }, .{ .color = r.rawColor(bottom), .offset = 1 } };
        return .{ .gradient = .{ .linear = .{ .stops = stops, .angle_degrees = 90 } } };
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
            .Icon => r.icon(props.stringOr(e, "name", ""), @floatCast(props.numberOr(e, "size", 18)), r.colorProp(e, "color", r.theme.ink), key, 0),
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
            .Svg => try r.svg(e, key),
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
            var line = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .expand = .horizontal, .margin = .{ .h = 14 }, .id_extra = id(key) +% i });
            defer line.deinit();
            for (0..columns) |c| {
                // Cells that arrive together come in one after another, rising.
                const enter: f32 = if (i + c < items.len) @floatCast(r.motion.appearAfter(try std.fmt.allocPrint(r.arena.allocator(), "{s}/{d}#cell", .{ key, i + c }), 0.5, @as(f64, @floatFromInt(c)) * 0.08)) else 1;
                var cell = dvui.box(@src(), .{}, .{ .expand = .both, .margin = .{ .w = if (c + 1 < columns) 14 else 0, .y = (1 - enter) * 10 }, .id_extra = id(key) +% i +% c +% 1 });
                defer cell.deinit();
                const saved_fade = r.fade;
                defer r.fade = saved_fade;
                r.fade = @min(r.fade, enter);
                if (i + c < items.len) try r.value(items[i + c], key, i + c);
            }
        }
    }

    fn card(r: *Renderer, e: *Element, key: []const u8) !void {
        const variant = props.stringOr(e, "variant", "outline");
        const soft = std.mem.eql(u8, variant, "soft");
        const fill = if (soft) r.theme.surface_soft else r.theme.surface;
        // A surface lit from above: a little lighter at the top, a hairline border,
        // and a soft, wide shadow underneath.
        var stops: [2]dvui.Gradient.Stop = undefined;
        const top = Rgb.mix(fill, r.theme.ink, if (soft) 0.045 else 0.03);
        var box = dvui.box(@src(), .{}, .{
            .expand = .both,
            .background = true,
            .color_fill = r.vgradient(top, fill, &stops),
            .border = dvui.Rect.all(1),
            .color_border = r.color(Rgb.mix(fill, r.theme.ink, if (soft) 0.07 else 0.09)),
            .corners = dvui.CornerRect.all(18),
            .padding = dvui.Rect.all(@floatCast(props.numberOr(e, "padding", 20))),
            .box_shadow = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = @intFromFloat(110 * r.fade) }, .offset = .{ .x = 0, .y = 10 }, .fade = 26, .shrink = 4 },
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
        const full = props.stringOr(e, "text", "");
        if (size >= 30) {
            // A big number stays on one line, shrinking to fit a narrow cell (measured
            // on the full text, so it does not jitter while counting up).
            var fitted = size;
            const avail = dvui.parentGet().data().contentRect().w;
            const natural = r.font(size, true).textSize(full).w;
            if (avail > 0 and natural > avail) fitted = @max(16, size * avail / natural);
            // Big numbers count up to their value.
            const text = try r.countUp(full, key);
            dvui.labelNoFmt(@src(), text, .{}, .{ .font = r.font(fitted, true).withLetterSpacing(-0.02), .color_text = r.color(fg), .padding = .{}, .id_extra = id(key) });
            return;
        }
        const text = full;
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
        const grouped = std.mem.indexOfScalar(u8, text[start..end], ',') != null;
        const shown = switch (decimals) {
            0 => if (grouped) try groupThousands(a, @intFromFloat(@round(v))) else try std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(@round(v)))}),
            1 => try std.fmt.allocPrint(a, "{d:.1}", .{v}),
            else => try std.fmt.allocPrint(a, "{d:.2}", .{v}),
        };
        return std.mem.concat(a, u8, &.{ text[0..start], shown, text[end..] });
    }

    /// `9412` as `9,412`.
    fn groupThousands(a: Allocator, n: i64) ![]const u8 {
        const digits = try std.fmt.allocPrint(a, "{d}", .{@abs(n)});
        var out: std.ArrayList(u8) = .empty;
        if (n < 0) try out.append(a, '-');
        for (digits, 0..) |d, i| {
            if (i > 0 and (digits.len - i) % 3 == 0) try out.append(a, ',');
            try out.append(a, d);
        }
        return out.items;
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

    fn badge(r: *Renderer, text: []const u8, tone: []const u8, icon_name: ?[]const u8, key: []const u8) void {
        const c = r.accent(tone);
        var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .background = true,
            .color_fill = r.color(Rgb.mix(r.bg, c, 0.13)),
            .border = dvui.Rect.all(1),
            .color_border = r.color(Rgb.mix(r.bg, c, 0.32)),
            .corners = dvui.CornerRect.all(100),
            .padding = .{ .x = 9, .y = 3, .w = 10, .h = 3 },
            .gravity_y = 0.5,
            .id_extra = id(key),
        });
        defer box.deinit();
        if (icon_name) |name| if (r.icon_family != null and ui.icons.nerd(name) != null) {
            const g = r.iconGlyph(name, 11.5);
            dvui.labelNoFmt(@src(), g.text, .{}, .{ .font = g.font, .color_text = r.color(c), .padding = .{ .w = 5 }, .gravity_y = 0.5, .id_extra = id(key) +% 1 });
        };
        dvui.labelNoFmt(@src(), text, .{}, .{ .font = r.font(12.5, true), .color_text = r.color(c), .padding = .{}, .gravity_y = 0.5, .id_extra = id(key) });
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
        var box = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .background = true,
            .color_fill = r.color(Rgb.mix(r.theme.canvas, r.bg, 0.35)),
            .border = dvui.Rect.all(1),
            .color_border = r.color(Rgb.mix(r.bg, r.theme.ink, 0.07)),
            .corners = dvui.CornerRect.all(12),
            .padding = .{ .x = 16, .y = 14, .w = 16, .h = 14 },
            .id_extra = id(key),
        });
        defer box.deinit();
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .background = false, .padding = .{}, .id_extra = id(key) });
        defer tl.deinit();
        const f = r.mono(13.5);
        var it: ui.syntax.Tokens = .{ .src = src };
        while (it.next()) |tok| {
            const c = switch (tok.kind) {
                .keyword => r.theme.purple,
                .string => r.theme.success,
                .number => r.theme.warning,
                .comment => r.theme.muted,
                .type_name => r.theme.info,
                .call => r.theme.pink,
                .punct => r.theme.secondary,
                .plain => r.theme.ink,
            };
            tl.addText(tok.text, .{ .font = f, .color_text = r.color(c) });
        }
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
        const outline = std.mem.eql(u8, variant, "outline");
        const disabled = props.boolean(e, "disabled");
        const icon_name = props.string(e, "icon");
        const has_icon = icon_name != null and (r.icon_family != null and ui.icons.nerd(icon_name.?) != null);
        const label = if (icon_only) (if (has_icon) "" else props.stringOr(e, "label", props.stringOr(e, "icon", "•"))) else props.stringOr(e, "label", "");
        const fill = if (solid) c else if (std.mem.eql(u8, variant, "soft")) Rgb.mix(r.bg, c, 0.16) else Rgb.mix(r.bg, r.theme.ink, 0.04);
        const ink = if (disabled) r.theme.muted else if (solid) r.theme.primary_ink else if (outline) r.theme.ink else c;
        var stops: [2]dvui.Gradient.Stop = undefined;
        var bw: dvui.ButtonWidget = undefined;
        bw.init(@src(), .{}, .{
            .background = true,
            // A solid button glows a little: lighter at the top.
            .color_fill = if (disabled) r.color(r.theme.surface_soft) else if (solid) r.vgradient(Rgb.mix(c, r.theme.ink, 0.16), Rgb.mix(c, r.bg, 0.08), &stops) else r.color(fill),
            .color_fill_hover = r.color(Rgb.mix(fill, r.theme.ink, 0.14)),
            .border = dvui.Rect.all(1),
            .color_border = r.color(if (solid) Rgb.mix(c, r.theme.ink, 0.25) else Rgb.mix(r.bg, r.theme.ink, 0.14)),
            .corners = dvui.CornerRect.all(10),
            .padding = if (icon_only) dvui.Rect.all(9) else .{ .x = 15, .y = 8, .w = 16, .h = 8 },
            .box_shadow = if (solid and !disabled) .{ .color = r.rawColor(c), .alpha = 0.35, .offset = .{ .y = 4 }, .fade = 14, .shrink = 2 } else null,
            .expand = if (props.boolean(e, "block")) .horizontal else null,
            .id_extra = id(key),
        });
        bw.processEvents();
        bw.drawBackground();
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .id_extra = id(key) +% 1 });
            defer line.deinit();
            if (has_icon) {
                const g = r.iconGlyph(icon_name.?, 14);
                dvui.labelNoFmt(@src(), g.text, .{}, .{ .font = g.font, .color_text = r.color(ink), .padding = .{ .w = if (label.len > 0) 8 else 0 }, .gravity_y = 0.5, .id_extra = id(key) +% 2 });
            }
            if (label.len > 0) dvui.labelNoFmt(@src(), label, .{}, .{ .font = r.font(14, true), .color_text = r.color(ink), .padding = .{}, .gravity_y = 0.5, .id_extra = id(key) +% 3 });
        }
        const clicked = bw.clicked();
        bw.deinit();
        if (clicked and !disabled and !r.rt.streaming) try r.press(e);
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
        // A column of numbers is right-aligned, header included.
        const numeric = try r.arena.allocator().alloc(bool, columns.len);
        for (numeric, 0..) |*n, ci| {
            n.* = rows.len > 0;
            for (rows) |rowv| if (rowv == .array and ci < rowv.array.len and rowv.array[ci] != .number) {
                n.* = false;
            };
        }
        {
            var head = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .expand = .horizontal, .padding = .{ .x = 4, .y = 4, .w = 4, .h = 10 }, .id_extra = id(key) +% 1 });
            defer head.deinit();
            for (columns, 0..) |c, i| {
                const text = try std.ascii.allocUpperString(r.arena.allocator(), props.display(c, r.arena.allocator()));
                var hcell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) +% i +% 7 });
                defer hcell.deinit();
                dvui.labelNoFmt(@src(), text, .{}, .{ .font = r.font(11, true).withLetterSpacing(0.06), .color_text = r.color(r.theme.muted), .padding = .{}, .id_extra = id(key) +% i });
            }
        }
        for (rows, 0..) |rowv, ri| {
            if (rowv != .array) continue;
            _ = dvui.separator(@src(), .{ .expand = .horizontal, .color_fill = r.color(Rgb.mix(r.bg, r.theme.ink, 0.07)), .id_extra = id(key) +% (ri + 1) * 31 });
            // Rows arrive one after another as the table streams.
            const saved_fade = r.fade;
            defer r.fade = saved_fade;
            r.fade = @min(r.fade, @as(f32, @floatCast(r.motion.appear(try std.fmt.allocPrint(r.arena.allocator(), "{s}#row{d}", .{ key, ri }), 0.35))));
            var line = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{
                .expand = .horizontal,
                .padding = .{ .x = 4, .y = 10, .w = 4, .h = 10 },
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
                    dvui.labelNoFmt(@src(), text, .{}, .{ .gravity_y = 0.5, .font = if (ci == 0) r.font(14, true) else if (numeric[ci]) r.mono(13.5) else r.font(14, false), .color_text = r.color(if (ci == 0) r.theme.ink else r.theme.secondary), .padding = .{}, .id_extra = id(key) +% ci });
                }
            }
        }
    }

    // ─── Chart ──────────────────────────────────────────────────────────────

    /// Text at a physical position.
    fn textAt(r: *const Renderer, f: dvui.Font, t: []const u8, x: f32, y: f32, s: f32, c: Rgb) void {
        const ts = f.textSize(t);
        dvui.renderText(.{ .font = f, .text = t, .rs = .{ .r = .{ .x = x, .y = y, .w = ts.w * s, .h = ts.h * s }, .s = s }, .color = r.rawColor(c) }) catch {};
    }

    fn disc(r: *const Renderer, center: dvui.Point.Physical, radius: f32, c: dvui.Color, fade: f32) void {
        _ = r;
        var path: dvui.Path.Builder = .init(dvui.currentWindow().lifo());
        defer path.deinit();
        path.addArc(center, radius, std.math.pi * 2, 0);
        path.build().fillConvex(.{ .color = .{ .color = c }, .fade = fade });
    }

    /// A smooth curve through points: Catmull-Rom segments as cubic Béziers, with the
    /// control points held between their neighbors so the curve never overshoots.
    fn smooth(path: *dvui.Path.Builder, pts: []const dvui.Point.Physical) void {
        if (pts.len == 0) return;
        if (pts.len < 3) {
            for (pts) |p| path.addPoint(p);
            return;
        }
        for (0..pts.len - 1) |i| {
            const p0 = pts[if (i == 0) 0 else i - 1];
            const p1 = pts[i];
            const p2 = pts[i + 1];
            const p3 = pts[@min(pts.len - 1, i + 2)];
            const lo = @min(p1.y, p2.y);
            const hi = @max(p1.y, p2.y);
            const c1: dvui.Point.Physical = .{ .x = p1.x + (p2.x - p0.x) / 6, .y = std.math.clamp(p1.y + (p2.y - p0.y) / 6, lo, hi) };
            const c2: dvui.Point.Physical = .{ .x = p2.x - (p3.x - p1.x) / 6, .y = std.math.clamp(p2.y - (p3.y - p1.y) / 6, lo, hi) };
            path.addCubicBezier(p1, c1, c2, p2);
        }
    }

    fn chart(r: *Renderer, e: *Element, key: []const u8) !void {
        const a = r.arena.allocator();
        const c = try ui.chart.read(a, e);
        const height: f32 = @floatCast(c.height orelse 230);
        const legend_h: f32 = if (c.series.len > 1 and c.kind != .pie and c.kind != .donut) 30 else 0;
        var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = height + 30 + legend_h }, .id_extra = id(key) });
        defer box.deinit();
        const rs = box.data().contentRectScale();
        const s = rs.s;
        if (c.categories.len == 0 or c.series.len == 0) return;
        const lifo = dvui.currentWindow().lifo();

        if (c.kind == .pie or c.kind == .donut) return r.pie(&c, rs, key);

        const range = c.range();
        const ticks = ui.chart.niceTicks(range.min, range.max, 4);
        const label_font = r.mono(11);
        const axis_w: f32 = 44 * s;
        const plot: dvui.Rect.Physical = .{ .x = rs.r.x + axis_w, .y = rs.r.y + 8 * s, .w = rs.r.w - axis_w - 10 * s, .h = height * s };
        const span = ticks.max - ticks.min;
        const yOf = struct {
            fn f(p: dvui.Rect.Physical, v: f64, t: ui.chart.Ticks, sp: f64) f32 {
                return p.y + p.h - @as(f32, @floatCast((v - t.min) / sp)) * p.h;
            }
        }.f;
        // Grid lines (the baseline a little stronger) and axis labels.
        for (0..ticks.count()) |i| {
            const tv = ticks.at(i);
            const y = yOf(plot, tv, ticks, span);
            var path: dvui.Path.Builder = .init(lifo);
            defer path.deinit();
            path.addPoint(.{ .x = plot.x, .y = y });
            path.addPoint(.{ .x = plot.x + plot.w, .y = y });
            const strength: f32 = if (tv == ticks.min) 0.16 else 0.06;
            dvui.Path.stroke(&.{path.build()}, .{ .thickness = 1 * s, .color = r.color(Rgb.mix(r.bg, r.theme.ink, strength)) });
            var nbuf: [32]u8 = undefined;
            const t = ui.chart.formatCompact(&nbuf, tv);
            const ts = label_font.textSize(t);
            r.textAt(label_font, t, rs.r.x + axis_w - 10 * s - ts.w * s, y - ts.h * s / 2, s, r.theme.muted);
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
            const bar_w = @min(group_w * 0.62 / per, 54 * s);
            const gap = @min(4 * s, bar_w * 0.12);
            for (0..n) |gi| {
                // Each group grows a moment after the one before it.
                const grow = r.motion.appearAfter(try std.fmt.allocPrint(a, "{s}#grow{d}", .{ key, gi }), 0.7, @as(f64, @floatFromInt(gi)) * 0.09);
                var base: f64 = 0;
                for (c.series, 0..) |sr, si| {
                    const v = r.motion.value(try std.fmt.allocPrint(a, "{s}#{d}.{d}", .{ key, si, gi }), sr.values[gi], 0) * grow;
                    const x0 = xOf(&c, plot, gi) - bar_w * per / 2 + (if (c.stacked) 0 else @as(f32, @floatFromInt(si)) * bar_w);
                    const y_top = yOf(plot, base + v, ticks, span);
                    const y_bot = yOf(plot, base, ticks, span);
                    if (c.stacked) base += v;
                    const top_seg = !c.stacked or si + 1 == c.series.len;
                    const round = dvui.CornerRect.Physical.round(@min(7 * s, bar_w / 2));
                    const corners: dvui.CornerRect.Physical = if (top_seg) .{ .tl = round.tl, .tr = round.tr, .bl = .square, .br = .square } else .{ .tl = .square, .tr = .square, .bl = .square, .br = .square };
                    const h = @abs(y_bot - y_top) - (if (c.stacked and si > 0) 2 * s else 0);
                    if (h <= 0.5) continue;
                    const sc = r.theme.seriesColor(si);
                    var stops: [2]dvui.Gradient.Stop = undefined;
                    var path: dvui.Path.Builder = .init(lifo);
                    defer path.deinit();
                    path.addRect(.{ .x = x0 + gap / 2, .y = @min(y_top, y_bot), .w = bar_w - gap, .h = h }, corners);
                    path.build().fillConvex(.{ .color = r.vgradient(Rgb.mix(sc, r.theme.ink, 0.12), Rgb.mix(sc, r.bg, 0.4), &stops) });
                }
            }
        } else {
            const pts = try a.alloc([]dvui.Point.Physical, c.series.len);
            for (c.series, pts, 0..) |sr, *col, si| {
                col.* = try a.alloc(dvui.Point.Physical, n);
                for (0..n) |i| {
                    const v = r.motion.value(try std.fmt.allocPrint(a, "{s}#{d}.{d}", .{ key, si, i }), sr.values[i], 0);
                    col.*[i] = .{ .x = xOf(&c, plot, i), .y = yOf(plot, v, ticks, span) };
                }
            }
            // The plot draws itself in, left to right.
            const sweep: f32 = @floatCast(r.motion.appear(try std.fmt.allocPrint(a, "{s}#draw", .{key}), 1.3));
            const clip_prev = dvui.clip(.{ .x = plot.x - 12 * s, .y = rs.r.y, .w = (plot.w + 24 * s) * sweep, .h = rs.r.h });
            defer dvui.clipSet(clip_prev);
            // Under each line, a wash of its color that fades toward the axis.
            if (c.kind != .scatter) {
                var si = c.series.len;
                while (si > 0) {
                    si -= 1;
                    const strength: f32 = if (c.kind == .area) 0.42 else if (c.series.len == 1) 0.22 else 0;
                    if (strength == 0) continue;
                    var path: dvui.Path.Builder = .init(lifo);
                    defer path.deinit();
                    smooth(&path, pts[si]);
                    path.addPoint(.{ .x = pts[si][n - 1].x, .y = plot.y + plot.h });
                    path.addPoint(.{ .x = pts[si][0].x, .y = plot.y + plot.h });
                    const col = r.rawColor(r.theme.seriesColor(si));
                    const stops = [_]dvui.Gradient.Stop{ .{ .color = col.opacity(strength), .offset = 0 }, .{ .color = col.opacity(0), .offset = 1 } };
                    dvui.Path.fill(&.{path.build()}, .{ .color = .{ .gradient = .{ .linear = .{ .stops = &stops, .angle_degrees = 90, .anchor = plot } } } });
                }
            }
            for (c.series, 0..) |_, si| {
                const col = r.rawColor(r.theme.seriesColor(si));
                if (c.kind == .scatter) {
                    for (pts[si]) |p| {
                        r.disc(p, 9 * s, col.opacity(0.18), 6 * s);
                        r.disc(p, 4.5 * s, col, 1);
                    }
                    continue;
                }
                var path: dvui.Path.Builder = .init(lifo);
                defer path.deinit();
                smooth(&path, pts[si]);
                const built = path.build();
                // A soft glow under a crisp line.
                dvui.Path.stroke(&.{built}, .{ .thickness = 9 * s, .color = .{ .color = col.opacity(0.10) }, .endcap_style = .round });
                dvui.Path.stroke(&.{built}, .{ .thickness = 5 * s, .color = .{ .color = col.opacity(0.16) }, .endcap_style = .round });
                dvui.Path.stroke(&.{built}, .{ .thickness = 2.6 * s, .color = .{ .color = col }, .endcap_style = .round });
                // The latest point, ringed.
                const last = pts[si][n - 1];
                const pulse: f32 = @floatCast(0.5 + 0.5 * @sin(r.motion.now * 3));
                r.disc(last, (9 + 3 * pulse) * s, col.opacity(0.22), 6 * s);
                r.disc(last, 5.5 * s, r.rawColor(r.bg), 1);
                r.disc(last, 3.5 * s, col, 1);
            }
        }
        // Category labels, thinned out when they would collide.
        var next_free: f32 = 0;
        for (c.categories, 0..) |cat, i| {
            const ts = label_font.textSize(cat);
            const x = std.math.clamp(xOf(&c, plot, i) - ts.w * s / 2, rs.r.x, rs.r.x + rs.r.w - ts.w * s);
            if (x < next_free) continue;
            r.textAt(label_font, cat, x, plot.y + plot.h + 9 * s, s, r.theme.muted);
            next_free = x + ts.w * s + 10 * s;
        }
        // Legend: rounded swatches.
        if (legend_h > 0) {
            const lf = r.font(12.5, false);
            var x = plot.x;
            const y = plot.y + plot.h + 32 * s;
            for (c.series, 0..) |sr, si| {
                var sw: dvui.Path.Builder = .init(lifo);
                defer sw.deinit();
                sw.addRect(.{ .x = x, .y = y + 3 * s, .w = 10 * s, .h = 10 * s }, dvui.CornerRect.Physical.round(3 * s));
                sw.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(si)) });
                r.textAt(lf, sr.name, x + 16 * s, y, s, r.theme.secondary);
                x += (lf.textSize(sr.name).w + 34) * s;
            }
        }
    }

    fn pie(r: *Renderer, c: *const ui.chart.Chart, rs: dvui.RectScale, key: []const u8) !void {
        const a = r.arena.allocator();
        const lifo = dvui.currentWindow().lifo();
        const s = rs.s;
        // Leave the legend room for its longest name and value.
        var legend_w: f32 = 0;
        for (c.categories) |cat| legend_w = @max(legend_w, r.font(13, false).textSize(cat).w);
        legend_w = (legend_w + 18 + 56 + 28) * s;
        const radius = @max(36 * s, @min(@min(rs.r.h / 2 - 10 * s, 112 * s), (rs.r.w - legend_w - 14 * s) / 2));
        const center: dvui.Point.Physical = .{ .x = rs.r.x + radius + 14 * s, .y = rs.r.y + rs.r.h / 2 };
        const slices = c.slices();
        var total: f64 = 0;
        const vals = try a.alloc(f64, slices.len);
        for (slices, vals, 0..) |v, *o, i| {
            o.* = @max(0, r.motion.value(try std.fmt.allocPrint(a, "{s}#0.{d}", .{ key, i }), v, 0));
            total += o.*;
        }
        if (total <= 0) return;
        // The chart sweeps around once as it appears.
        const turn: f32 = @floatCast(r.motion.appear(try std.fmt.allocPrint(a, "{s}#draw", .{key}), 1.1));
        var angle: f32 = -std.math.pi / 2.0;
        const donut = c.kind == .donut;
        const ring = radius * 0.3;
        // A faint track under the ring.
        if (donut) {
            var track: dvui.Path.Builder = .init(lifo);
            defer track.deinit();
            track.addArc(center, radius - ring / 2, std.math.pi * 2, 0);
            dvui.Path.stroke(&.{track.build()}, .{ .thickness = ring, .color = r.color(Rgb.mix(r.bg, r.theme.ink, 0.05)), .closed = true });
        }
        for (vals, 0..) |v, i| {
            const sweep: f32 = @as(f32, @floatCast(v / total * std.math.tau)) * turn;
            const col = r.rawColor(r.theme.seriesColor(i));
            var path: dvui.Path.Builder = .init(lifo);
            defer path.deinit();
            if (donut) {
                // Slices of the ring with a hairline gap between them.
                const gap: f32 = if (vals.len > 1) @min(0.035, sweep * 0.25) else 0;
                if (sweep - gap > 0.001) {
                    path.addArc(center, radius - ring / 2, angle + sweep - gap, angle);
                    dvui.Path.stroke(&.{path.build()}, .{ .thickness = ring, .color = .{ .color = col } });
                }
            } else {
                path.addPoint(center);
                path.addArc(center, radius, angle + sweep, angle);
                path.build().fillConvex(.{ .color = .{ .color = col } });
            }
            angle += sweep;
        }
        // In the hole: the largest share, or the total.
        if (donut) {
            var top: usize = 0;
            for (slices, 0..) |v, i| if (v > slices[top]) {
                top = i;
            };
            var nbuf: [32]u8 = undefined;
            const big = if (c.format == .percent)
                try std.fmt.allocPrint(a, "{d:.0}%", .{slices[top] / @max(c.total(), 1e-9) * 100})
            else
                ui.chart.formatCompact(&nbuf, c.total());
            const sub = if (c.format == .percent) c.categories[top] else "total";
            const bf = r.font(@min(26, radius / s * 0.36), true);
            const sf = r.font(11.5, false);
            const bs = bf.textSize(big);
            const ss = sf.textSize(sub);
            r.textAt(bf, big, center.x - bs.w * s / 2, center.y - (bs.h + ss.h) * s / 2, s, r.theme.ink);
            r.textAt(sf, sub, center.x - ss.w * s / 2, center.y - (bs.h + ss.h) * s / 2 + bs.h * s, s, r.theme.muted);
        }
        // The legend: name, then the value right-aligned.
        const font_ = r.font(13, false);
        const vfont = r.mono(12.5);
        const row_h: f32 = 26 * s;
        const x = center.x + radius + 28 * s;
        const right = rs.r.x + rs.r.w - 4 * s;
        var y = center.y - @as(f32, @floatFromInt(slices.len)) * row_h / 2;
        for (c.categories, 0..) |cat, i| {
            var nbuf: [32]u8 = undefined;
            const shown = if (c.format == .percent)
                try std.fmt.allocPrint(a, "{d:.0}%", .{slices[i] / @max(c.total(), 1e-9) * 100})
            else
                ui.chart.formatCompact(&nbuf, slices[i]);
            var sw: dvui.Path.Builder = .init(lifo);
            defer sw.deinit();
            sw.addRect(.{ .x = x, .y = y + 4 * s, .w = 10 * s, .h = 10 * s }, dvui.CornerRect.Physical.round(3 * s));
            sw.build().fillConvex(.{ .color = r.color(r.theme.seriesColor(i)) });
            r.textAt(font_, cat, x + 18 * s, y, s, r.theme.ink);
            const vs = vfont.textSize(shown);
            r.textAt(vfont, shown, right - vs.w * s, y + 1 * s, s, r.theme.secondary);
            y += row_h;
        }
    }

    // ─── Svg ────────────────────────────────────────────────────────────────

    /// `Svg` drawn with real vector paths: anti-aliased fills and strokes, scaled to
    /// the width available with the viewBox's aspect ratio.
    fn svg(r: *Renderer, e: *Element, key: []const u8) !void {
        var vb: [4]f64 = .{ 0, 0, 100, 100 };
        var it = std.mem.tokenizeAny(u8, props.stringOr(e, "viewBox", ""), " ,");
        var n: usize = 0;
        while (it.next()) |tok| : (n += 1) {
            if (n == 4) break;
            vb[n] = std.fmt.parseFloat(f64, tok) catch break;
        }
        if (vb[2] <= 0 or vb[3] <= 0) return;
        var outer = dvui.box(@src(), .{}, .{ .expand = .horizontal, .id_extra = id(key) });
        defer outer.deinit();
        const avail = outer.data().contentRect().w;
        var w: f32 = if (avail > 0) avail else 320;
        if (props.number(e, "width")) |px| w = @min(w, @as(f32, @floatCast(px)));
        const h = w * @as(f32, @floatCast(vb[3] / vb[2]));
        var box = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = w, .h = h }, .max_size_content = .{ .w = w, .h = h }, .gravity_x = 0.5, .id_extra = id(key) +% 1 });
        const rs = box.data().contentRectScale();
        const k = @as(f64, rs.r.w) / vb[2];
        const base: ui.geometry.Matrix = .{ .a = k, .d = k, .e = rs.r.x - vb[0] * k, .f = rs.r.y - vb[1] * k };
        // Shapes draw in on appearance: opacity follows the element's fade.
        for (props.list(e, "children")) |child| try r.svgShape(child, base, rs.s);
        box.deinit();
        if (props.string(e, "label")) |label| dvui.labelNoFmt(@src(), label, .{}, .{ .font = r.font(12.5, false).withStyle(.italic), .color_text = r.color(r.theme.muted), .gravity_x = 0.5, .padding = .{ .y = 6 }, .id_extra = id(key) +% 2 });
    }

    fn svgPaint(r: *Renderer, e: *const Element, name: []const u8) ?dvui.Color {
        const s = props.string(e, name) orelse return null;
        if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "transparent")) return null;
        const c = r.rawColor(r.theme.parse(s) orelse r.theme.ink);
        return c.opacity(@floatCast(std.math.clamp(props.numberOr(e, "opacity", 1), 0, 1)));
    }

    fn svgPoly(r: *Renderer, pts: []const [2]f64, m: ui.geometry.Matrix, closed: bool, fill: ?dvui.Color, stroke: ?dvui.Color, width: f32) void {
        _ = r;
        if (pts.len == 0) return;
        const lifo = dvui.currentWindow().lifo();
        var path: dvui.Path.Builder = .init(lifo);
        defer path.deinit();
        for (pts) |p| {
            const t = m.apply(p[0], p[1]);
            path.addPoint(.{ .x = @floatCast(t[0]), .y = @floatCast(t[1]) });
        }
        const built = path.build();
        if (fill) |c| if (pts.len >= 3) dvui.Path.fill(&.{built}, .{ .color = .{ .color = c } });
        if (stroke) |c| dvui.Path.stroke(&.{built}, .{ .thickness = width, .color = .{ .color = c }, .closed = closed and pts.len > 2, .endcap_style = .round });
    }

    fn svgShape(r: *Renderer, v: Value, m: ui.geometry.Matrix, s: f32) !void {
        const e = switch (v) {
            .element => |el| el,
            else => return,
        };
        const a = r.arena.allocator();
        const geo = ui.geometry;
        const T = enum { Circle, Ellipse, Rect, Line, Path, Polyline, Polygon, SvgText, G };
        const t = std.meta.stringToEnum(T, e.type_name) orelse return;
        const width: f32 = @as(f32, @floatCast(props.numberOr(e, "strokeWidth", 1.5) * m.scale()));
        const fillOf = struct {
            fn f(rr: *Renderer, el: *const Element) ?dvui.Color {
                if (props.string(el, "fill") != null) return rr.svgPaint(el, "fill");
                if (props.string(el, "stroke") != null) return null;
                return rr.rawColor(rr.theme.ink);
            }
        }.f;
        switch (t) {
            .Circle, .Ellipse => {
                const rx = props.numberOr(e, if (t == .Circle) "r" else "rx", 0);
                const ry = props.numberOr(e, if (t == .Circle) "r" else "ry", 0);
                r.svgPoly(try geo.ellipsePoints(a, props.numberOr(e, "cx", 0), props.numberOr(e, "cy", 0), rx, ry), m, true, fillOf(r, e), r.svgPaint(e, "stroke"), width);
            },
            .Rect => {
                const x = props.numberOr(e, "x", 0);
                const y = props.numberOr(e, "y", 0);
                const w = props.numberOr(e, "width", 0);
                const h = props.numberOr(e, "height", 0);
                const rad = std.math.clamp(props.numberOr(e, "rx", 0), 0, @min(w, h) / 2);
                var pts: std.ArrayList([2]f64) = .empty;
                if (rad <= 0) {
                    try pts.appendSlice(a, &.{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } });
                } else {
                    // Rounded corners, a quarter circle each.
                    const corners = [_][3]f64{ .{ x + w - rad, y + rad, -std.math.pi / 2.0 }, .{ x + w - rad, y + h - rad, 0 }, .{ x + rad, y + h - rad, std.math.pi / 2.0 }, .{ x + rad, y + rad, std.math.pi } };
                    for (corners) |cn| for (0..7) |k| {
                        const ang = cn[2] + @as(f64, @floatFromInt(k)) / 6 * std.math.pi / 2.0;
                        try pts.append(a, .{ cn[0] + rad * @cos(ang), cn[1] + rad * @sin(ang) });
                    };
                }
                r.svgPoly(pts.items, m, true, fillOf(r, e), r.svgPaint(e, "stroke"), width);
            },
            .Line => {
                const pts = [_][2]f64{ .{ props.numberOr(e, "x1", 0), props.numberOr(e, "y1", 0) }, .{ props.numberOr(e, "x2", 0), props.numberOr(e, "y2", 0) } };
                r.svgPoly(&pts, m, false, null, r.svgPaint(e, "stroke") orelse r.rawColor(r.theme.ink), width);
            },
            .Polyline, .Polygon => {
                const pts = try geo.parsePoints(a, props.stringOr(e, "points", ""));
                const closed = t == .Polygon;
                const fill = if (closed) fillOf(r, e) else r.svgPaint(e, "fill");
                const stroke = r.svgPaint(e, "stroke") orelse (if (!closed) r.rawColor(r.theme.ink) else null);
                r.svgPoly(pts, m, closed, fill, stroke, width);
            },
            .Path => {
                const subs = (try geo.flattenPath(a, props.stringOr(e, "d", ""))) orelse return;
                const fill = r.svgPaint(e, "fill");
                const stroke = r.svgPaint(e, "stroke") orelse (if (fill == null) r.rawColor(r.theme.ink) else null);
                for (subs) |sp| r.svgPoly(sp.pts.items, m, sp.closed, fill, stroke, width);
            },
            .SvgText => {
                const p = m.apply(props.numberOr(e, "x", 0), props.numberOr(e, "y", 0));
                const size: f32 = @floatCast(props.numberOr(e, "size", 14) * m.scale() / s);
                const bold = !std.mem.eql(u8, props.stringOr(e, "weight", "normal"), "normal");
                const f = r.font(@max(6, size), bold);
                const text = props.stringOr(e, "text", "");
                const ts = f.textSize(text);
                const anchor = props.stringOr(e, "anchor", "start");
                var x: f32 = @floatCast(p[0]);
                if (std.mem.eql(u8, anchor, "middle")) x -= ts.w * s / 2 else if (std.mem.eql(u8, anchor, "end")) x -= ts.w * s;
                // `y` is the baseline; the text box hangs from its top.
                const y: f32 = @as(f32, @floatCast(p[1])) - ts.h * s * 0.78;
                const col = r.svgPaint(e, "fill") orelse r.rawColor(r.theme.ink);
                dvui.renderText(.{ .font = f, .text = text, .rs = .{ .r = .{ .x = x, .y = y, .w = ts.w * s, .h = ts.h * s }, .s = s }, .color = col }) catch {};
            },
            .G => {
                const inner = m.mul(geo.parseTransform(props.stringOr(e, "transform", "")));
                for (props.list(e, "children")) |child| try r.svgShape(child, inner, s);
            },
        }
    }
};
