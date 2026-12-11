//! The interactive terminal viewer: one streamed OpenUI response, drawn live.
//!
//! A host feeds it text as it arrives (`receive`) and calls `frame` about 60 times a
//! second. The viewer paces the reveal, re-parses, animates, draws only what changed,
//! and routes keys to the focused component:
//!
//!     Tab / Shift-Tab  focus the next / previous control
//!     Enter, Space     press, toggle, open, flip
//!     ← →              choose an option, move a slider, scroll a carousel
//!     ↑ ↓, PgUp/PgDn   scroll (or move in an open dropdown)
//!     Esc              leave the focused control;  q, Ctrl-C  quit

const std = @import("std");
const Allocator = std.mem.Allocator;
const openui = @import("openui");
const ui = @import("openui-ui");
const term_mod = @import("term.zig");
const screen_mod = @import("screen.zig");
const render = @import("render.zig");
const Key = term_mod.Key;
const Value = openui.value.Value;
const Element = openui.value.Element;
const Rgb = ui.color.Rgb;
const Theme = ui.color.Theme;
const props = ui.props;

const Particle = struct { x: f64, y: f64, vx: f64, vy: f64, color: Rgb, glyph: u21, born: f64 };

pub const Options = struct {
    theme: *const Theme = &Theme.dark,
    tools: ?openui.runtime.ToolProvider = null,
    /// Host events (`@ToAssistant`, `@OpenUrl`, custom actions).
    on_action: ?openui.runtime.ActionHandler = null,
    /// A title shown in the status bar.
    title: []const u8 = "OpenUI",
};

pub const Viewer = struct {
    gpa: Allocator,
    rt: openui.runtime.Runtime,
    options: Options,
    screen: screen_mod.Screen,
    motion: ui.anim.Motion,
    pacer: openui.pacer.Pacer = .{},
    widgets: std.StringHashMapUnmanaged(render.WidgetState) = .empty,
    submitted: std.StringHashMapUnmanaged(void) = .empty,
    celebrating: std.StringHashMapUnmanaged(void) = .empty,
    particles: std.ArrayList(Particle) = .empty,
    frame_arena: std.heap.ArenaAllocator,
    /// The focusables drawn last frame (in `frame_arena`).
    focusables: []const render.Focusable = &.{},
    focus: ?[]u8 = null,
    /// The full text received so far; `shown` bytes of it are revealed.
    received: std.ArrayList(u8) = .empty,
    shown: usize = 0,
    done: bool = false,
    scroll: i32 = 0,
    /// Keep the end of the page in view while it grows, until the user scrolls.
    follow: bool = true,
    content_height: i32 = 0,
    time: f64 = 0,
    last_ns: ?i128 = null,
    last_timer_tick: f64 = 0,
    status: []const u8 = "",
    status_buf: [160]u8 = undefined,
    /// A widget (a caret, a running timer) wants frames.
    animating: bool = false,

    pub fn init(gpa: Allocator, lib: *const openui.library.Library, options: Options) Viewer {
        return .{
            .gpa = gpa,
            .rt = .init(gpa, lib, .{ .tools = options.tools, .on_action = options.on_action }),
            .options = options,
            .screen = .init(gpa, options.theme.canvas),
            .motion = .init(gpa),
            .frame_arena = .init(gpa),
        };
    }

    pub fn deinit(v: *Viewer) void {
        var it = v.widgets.keyIterator();
        while (it.next()) |k| v.gpa.free(k.*);
        v.widgets.deinit(v.gpa);
        var si = v.submitted.keyIterator();
        while (si.next()) |k| v.gpa.free(k.*);
        v.submitted.deinit(v.gpa);
        var ci = v.celebrating.keyIterator();
        while (ci.next()) |k| v.gpa.free(k.*);
        v.celebrating.deinit(v.gpa);
        v.particles.deinit(v.gpa);
        if (v.focus) |f| v.gpa.free(f);
        v.received.deinit(v.gpa);
        v.frame_arena.deinit();
        v.motion.deinit();
        v.screen.deinit();
        v.rt.deinit();
    }

    /// The response text so far; `complete` when the stream ended.
    pub fn receive(v: *Viewer, text: []const u8, complete: bool) Allocator.Error!void {
        if (text.len < v.received.items.len or !std.mem.startsWith(u8, text, v.received.items)) {
            // A new response replaces the old one.
            v.received.clearRetainingCapacity();
            v.pacer.reset();
            v.shown = 0;
            v.done = false;
            v.follow = true;
        }
        try v.received.appendSlice(v.gpa, text[v.received.items.len..]);
        v.pacer.receive(v.received.items.len);
        if (complete) {
            v.pacer.finish();
            v.done = true;
        }
    }

    /// Appends a chunk of the response.
    pub fn push(v: *Viewer, chunk: []const u8) Allocator.Error!void {
        try v.received.appendSlice(v.gpa, chunk);
        v.pacer.receive(v.received.items.len);
    }

    /// Marks the end of the stream.
    pub fn finish(v: *Viewer) void {
        v.pacer.finish();
        v.done = true;
    }

    fn setStatus(v: *Viewer, comptime fmt: []const u8, args: anytype) void {
        v.status = std.fmt.bufPrint(&v.status_buf, fmt, args) catch "";
    }

    // ─── Frames ─────────────────────────────────────────────────────────────

    /// Advances to `now_ns`: reveals paced text, ticks timers and queries, and draws.
    /// Returns the bytes to write to the terminal.
    pub fn frame(v: *Viewer, now_ns: i128, cols: u16, rows: u16) ![]const u8 {
        const dt: u64 = if (v.last_ns) |l| @intCast(@max(0, now_ns - l)) else 0;
        v.last_ns = now_ns;
        v.time += @as(f64, @floatFromInt(dt)) / std.time.ns_per_s;

        // Reveal: the parser sees the paced prefix; the end of the stream finalizes it.
        const next = v.pacer.advance(v.received.items, dt);
        const finished = v.done and v.pacer.caughtUp();
        if (next != v.shown or (finished and v.rt.streaming)) {
            v.shown = next;
            try v.rt.update(v.received.items[0..v.shown], !finished);
        }
        try v.rt.tick(now_ns);
        try v.tickTimers();

        try v.screen.resize(cols, rows);
        try v.draw();
        return v.screen.diff();
    }

    /// True while the viewer wants frames even without input (streaming, animating).
    pub fn busy(v: *const Viewer) bool {
        return !v.pacer.done() or v.rt.streaming or v.motion.busy() or v.particles.items.len > 0 or v.animating or v.anyTimerRunning();
    }

    fn anyTimerRunning(v: *const Viewer) bool {
        var it = v.widgets.valueIterator();
        while (it.next()) |w| if (w.running) return true;
        return false;
    }

    fn tickTimers(v: *Viewer) !void {
        if (v.time - v.last_timer_tick < 1) return;
        v.last_timer_tick = v.time;
        for (v.focusables) |fc| {
            if (fc.kind != .timer) continue;
            const w = v.widgets.getPtr(fc.key) orelse continue;
            if (!w.running) continue;
            const b = switch (props.get(fc.element, "seconds")) {
                .binding => |bb| bb,
                else => continue,
            };
            const left = v.rt.bindingValue(b).toNumber();
            if (left <= 1) w.running = false;
            try v.rt.setBinding(b, .{ .number = @max(0, left - 1) });
        }
    }

    fn draw(v: *Viewer) !void {
        _ = v.frame_arena.reset(.retain_capacity);
        const a = v.frame_arena.allocator();
        const theme = v.options.theme;
        v.screen.clear();
        v.motion.begin(v.time);
        defer v.motion.end();

        const view_h: i32 = @as(i32, v.screen.rows) - 1;
        const width: i32 = @min(@as(i32, v.screen.cols) - 4, 112);
        const left: i32 = @divTrunc(@as(i32, v.screen.cols) - width, 2);

        const tree = try v.rt.tree();
        var f: render.Frame = .{
            .a = a,
            .gpa = v.gpa,
            .screen = &v.screen,
            .theme = theme,
            .motion = &v.motion,
            .rt = &v.rt,
            .widgets = &v.widgets,
            .focused = v.focus,
            .origin = 1 - v.scroll,
            .view_top = v.scroll - 1,
            .view_bottom = v.scroll + view_h - 1,
            .submitted = &v.submitted,
            .time = v.time,
            .bg = theme.canvas,
        };
        if (tree) |root| {
            v.content_height = try render.drawElement(&f, root, .{ .x = left, .y = 0, .w = width }, "", 0) + 1;
        } else {
            v.content_height = 1;
            const waiting = if (v.received.items.len == 0) "Waiting for the response…" else "Reading…";
            const pulse: f32 = @floatCast(0.5 + 0.5 * @sin(v.time * 4));
            _ = render.text(&f, left, 0, waiting, left + width, .{ .fg = Rgb.mix(theme.muted, theme.ink, pulse), .attrs = .{ .italic = true } });
        }
        v.focusables = f.focusables.items;

        // Follow the end while streaming; keep the focused control in view.
        const max_scroll = @max(0, v.content_height - view_h + 1);
        if (v.follow) v.scroll = max_scroll;
        v.scroll = std.math.clamp(v.scroll, 0, max_scroll);

        try v.celebrate(f.celebrations.items);
        v.drawParticles();
        v.drawStatus(view_h);
        v.animating = f.animating;
    }

    fn drawStatus(v: *Viewer, y: i32) void {
        const theme = v.options.theme;
        const s = &v.screen;
        s.fill(0, y, s.cols, 1, theme.surface);
        const streaming = !v.done or !v.pacer.caughtUp();
        const dot: []const u8 = if (streaming) "●" else "✓";
        const pulse: f32 = if (streaming) @floatCast(0.55 + 0.45 * @sin(v.time * 6)) else 1;
        var x: i32 = 1;
        x = s.text(x, y, dot, x + 2, .{ .fg = Rgb.mix(theme.surface, if (streaming) theme.primary else theme.success, pulse), .bg = theme.surface });
        x = s.text(x + 1, y, v.options.title, s.cols, .{ .fg = theme.ink, .bg = theme.surface, .attrs = .{ .bold = true } });
        var buf: [96]u8 = undefined;
        const kb = @as(f64, @floatFromInt(v.shown)) / 1024;
        const info = if (streaming)
            std.fmt.bufPrint(&buf, "  streaming · {d:.1} KB · {d} statements", .{ kb, v.rt.result.statement_count }) catch ""
        else
            std.fmt.bufPrint(&buf, "  done · {d:.1} KB · {d} statements", .{ kb, v.rt.result.statement_count }) catch "";
        x = s.text(x, y, info, s.cols, .{ .fg = theme.muted, .bg = theme.surface });
        if (v.status.len > 0) x = s.text(x + 2, y, v.status, s.cols, .{ .fg = theme.info, .bg = theme.surface });
        const hint = "tab focus · ⏎ press · ↑↓ scroll · q quit";
        const hw: i32 = @intCast(screen_mod.textWidth(hint));
        if (x + hw + 2 < s.cols) _ = s.text(@as(i32, s.cols) - hw - 1, y, hint, s.cols, .{ .fg = theme.muted, .bg = theme.surface });
    }

    // ─── Celebration ────────────────────────────────────────────────────────

    fn celebrate(v: *Viewer, active: []const []const u8) !void {
        // A Celebration whose condition just turned true bursts confetti.
        for (active) |key| {
            if (v.celebrating.contains(key)) continue;
            try v.celebrating.put(v.gpa, try v.gpa.dupe(u8, key), {});
            var prng = std.Random.DefaultPrng.init(@bitCast(@as(i64, @intFromFloat(v.time * 1000))));
            const r = prng.random();
            const glyphs = [_]u21{ '✦', '●', '▲', '■', '✶', '◆', '❖' };
            for (0..90) |_| {
                try v.particles.append(v.gpa, .{
                    .x = @as(f64, @floatFromInt(v.screen.cols)) * (0.3 + 0.4 * r.float(f64)),
                    .y = @as(f64, @floatFromInt(v.screen.rows)) * 0.6,
                    .vx = (r.float(f64) - 0.5) * 70,
                    .vy = -20 - r.float(f64) * 35,
                    .color = v.options.theme.seriesColor(r.uintLessThan(usize, 8)),
                    .glyph = glyphs[r.uintLessThan(usize, glyphs.len)],
                    .born = v.time,
                });
            }
        }
        // A celebration that turned false may fire again later.
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(v.gpa);
        var it = v.celebrating.keyIterator();
        while (it.next()) |k| {
            const still = for (active) |a| {
                if (std.mem.eql(u8, a, k.*)) break true;
            } else false;
            if (!still) try stale.append(v.gpa, k.*);
        }
        for (stale.items) |k| {
            _ = v.celebrating.remove(k);
            v.gpa.free(k);
        }
    }

    fn drawParticles(v: *Viewer) void {
        var i: usize = 0;
        while (i < v.particles.items.len) {
            const p = &v.particles.items[i];
            const age = v.time - p.born;
            if (age > 2.4) {
                _ = v.particles.swapRemove(i);
                continue;
            }
            const x = p.x + p.vx * age;
            const y = p.y + p.vy * age + 22 * age * age;
            const fade: f32 = @floatCast(std.math.clamp(2.4 - age, 0, 1));
            _ = v.screen.put(@intFromFloat(x), @intFromFloat(y), p.glyph, .{ .fg = Rgb.mix(v.options.theme.canvas, p.color, fade) });
            i += 1;
        }
    }

    // ─── Input ──────────────────────────────────────────────────────────────

    fn focused(v: *const Viewer) ?render.Focusable {
        const key = v.focus orelse return null;
        for (v.focusables) |fc| if (std.mem.eql(u8, fc.key, key)) return fc;
        return null;
    }

    fn setFocus(v: *Viewer, key: ?[]const u8) !void {
        if (v.focus) |old| v.gpa.free(old);
        v.focus = if (key) |k| try v.gpa.dupe(u8, k) else null;
        if (v.focused()) |fc| {
            const view_h: i32 = @as(i32, v.screen.rows) - 2;
            if (fc.top < v.scroll) v.scroll = fc.top;
            if (fc.bottom > v.scroll + view_h) v.scroll = fc.bottom - view_h;
            v.follow = false;
        }
    }

    fn moveFocus(v: *Viewer, dir: i32) !void {
        if (v.focusables.len == 0) return;
        var index: ?usize = null;
        if (v.focus) |k| for (v.focusables, 0..) |fc, i| if (std.mem.eql(u8, fc.key, k)) {
            index = i;
        };
        const n: i32 = @intCast(v.focusables.len);
        const next: usize = if (index) |i|
            @intCast(@mod(@as(i32, @intCast(i)) + dir, n))
        else if (dir > 0) 0 else @intCast(n - 1);
        try v.setFocus(v.focusables[next].key);
    }

    fn scrollBy(v: *Viewer, rows: i32) void {
        v.follow = false;
        v.scroll = @max(0, v.scroll + rows);
        const max_scroll = @max(0, v.content_height - (@as(i32, v.screen.rows) - 1) + 1);
        if (v.scroll >= max_scroll) {
            v.scroll = max_scroll;
            v.follow = true;
        }
    }

    /// Handles a key; returns false when the viewer should quit.
    pub fn handleKey(v: *Viewer, key: Key) !bool {
        if (key == .ctrl and key.ctrl == 'c') return false;
        const fc = v.focused();
        const editing = if (fc) |c| c.kind == .input or c.kind == .textarea else false;
        switch (key) {
            .tab, .back_tab => {
                try v.moveFocus(if (key == .tab) 1 else -1);
                return true;
            },
            .escape => {
                if (fc) |c| if (v.widgets.getPtr(c.key)) |w| if (w.open) {
                    w.open = false;
                    return true;
                };
                try v.setFocus(null);
                return true;
            },
            .page_up => v.scrollBy(-(@as(i32, v.screen.rows) - 3)),
            .page_down => v.scrollBy(@as(i32, v.screen.rows) - 3),
            .scroll_up => v.scrollBy(-3),
            .scroll_down => v.scrollBy(3),
            .home => if (!editing) v.scrollBy(-1_000_000),
            .end => if (!editing) v.scrollBy(1_000_000),
            else => {},
        }
        const c = fc orelse {
            switch (key) {
                .up => v.scrollBy(-1),
                .down => v.scrollBy(1),
                .char => |ch| if (ch[0] == 'q') return false,
                else => {},
            }
            return true;
        };
        if (!editing and key == .char and key.char[0] == 'q') return false;
        try v.control(c, key);
        return true;
    }

    fn binding(e: *const Element, name: []const u8) ?openui.value.Binding {
        return switch (props.get(e, name)) {
            .binding => |b| b,
            else => null,
        };
    }

    fn isActivate(key: Key) bool {
        return key == .enter or (key == .char and key.char[0] == ' ');
    }

    fn control(v: *Viewer, c: render.Focusable, key: Key) !void {
        const e = c.element;
        const w = v.widgets.getPtr(c.key);
        switch (c.kind) {
            .button, .pressable => if (isActivate(key)) try v.press(c),
            .link => if (isActivate(key)) {
                var fields = [_]openui.value.Field{ .{ .key = "type", .value = .{ .string = "open_url" } }, .{ .key = "url", .value = props.get(e, "url") } };
                try v.rt.triggerAction(props.stringOr(e, "text", ""), null, .{ .object = &fields });
            },
            .input, .textarea => try v.edit(c, key),
            .checkbox => if (isActivate(key)) if (binding(e, "checked")) |b| {
                try v.rt.setBinding(b, .{ .boolean = !v.rt.bindingValue(b).truthy() });
            },
            .select => {
                const opts = props.list(e, "options");
                const ws = w orelse return;
                if (ws.open) {
                    switch (key) {
                        .up => ws.highlighted -|= 1,
                        .down => ws.highlighted = @min(ws.highlighted + 1, opts.len -| 1),
                        .enter => {
                            if (binding(e, "value")) |b| if (ws.highlighted < opts.len) try v.rt.setBinding(b, optionValue(opts[ws.highlighted]));
                            ws.open = false;
                        },
                        else => {},
                    }
                } else switch (key) {
                    .enter, .char => if (isActivate(key)) {
                        ws.open = true;
                    },
                    .left, .right => try v.cycle(e, if (key == .left) -1 else 1),
                    .up => v.scrollBy(-1),
                    .down => v.scrollBy(1),
                    else => {},
                }
            },
            .segmented, .radio => switch (key) {
                .left, .up => try v.cycle(e, -1),
                .right, .down => try v.cycle(e, 1),
                else => {},
            },
            .slider => switch (key) {
                .left, .right => if (binding(e, "value")) |b| {
                    const lo = props.numberOr(e, "min", 0);
                    const hi = props.numberOr(e, "max", 100);
                    const step = props.numberOr(e, "step", @max((hi - lo) / 50, 1e-9));
                    const cur = v.rt.bindingValue(b).toNumber();
                    const next = std.math.clamp(cur + (if (key == .left) -step else step), lo, hi);
                    try v.rt.setBinding(b, .{ .number = @round(next / step) * step });
                },
                .up => v.scrollBy(-1),
                .down => v.scrollBy(1),
                else => {},
            },
            .popover => if (isActivate(key)) if (w) |ws| {
                ws.open = !ws.open;
            },
            .flashcard => if (isActivate(key)) if (w) |ws| {
                ws.flipped = !ws.flipped;
            },
            .carousel => if (w) |ws| switch (key) {
                .left => ws.scroll -|= 1,
                .right => ws.scroll += 1,
                else => {},
            },
            .timer => if (w) |ws| {
                if (isActivate(key)) ws.running = !ws.running;
                if (key == .char and key.char[0] == 'r') if (binding(e, "seconds")) |b| {
                    ws.running = false;
                    try v.rt.setBinding(b, v.rt.result.stateDefault(b.target) orelse .{ .number = 0 });
                };
            },
        }
    }

    /// Selects the previous or next option of a Select, SegmentedControl or RadioGroup.
    fn cycle(v: *Viewer, e: *const Element, dir: i32) !void {
        const b = binding(e, "value") orelse return;
        const opts = props.list(e, "options");
        if (opts.len == 0) return;
        const cur = v.rt.bindingValue(b);
        var index: i32 = -1;
        for (opts, 0..) |o, i| {
            const val = optionValue(o);
            if (cur == .string and val == .string and std.mem.eql(u8, cur.string, val.string)) index = @intCast(i);
        }
        const n: i32 = @intCast(opts.len);
        const next: usize = @intCast(@mod(if (index < 0) (if (dir > 0) @as(i32, 0) else n - 1) else index + dir, n));
        try v.rt.setBinding(b, optionValue(opts[next]));
    }

    fn optionValue(o: Value) Value {
        return switch (o) {
            .object => o.get("value") orelse .null,
            else => o,
        };
    }

    fn edit(v: *Viewer, c: render.Focusable, key: Key) !void {
        const b = binding(c.element, "value") orelse return;
        var scratch: std.heap.ArenaAllocator = .init(v.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const cur = props.display(v.rt.bindingValue(b), a);
        var next: std.ArrayList(u8) = .empty;
        try next.appendSlice(a, cur);
        switch (key) {
            .char => try next.appendSlice(a, key.text()),
            .backspace => {
                var cut = next.items.len;
                while (cut > 0) {
                    cut -= 1;
                    if (next.items[cut] & 0xC0 != 0x80) break;
                }
                next.shrinkRetainingCapacity(cut);
            },
            .enter => if (c.kind == .textarea) try next.append(a, '\n') else {
                // Enter in a field submits its form, like a browser.
                for (v.focusables) |other| if (other.kind == .button and other.form != null and c.form != null and std.mem.eql(u8, other.form.?, c.form.?)) {
                    try v.press(other);
                    return;
                };
                return;
            },
            .up, .down => {
                v.scrollBy(if (key == .up) -1 else 1);
                return;
            },
            else => return,
        }
        // A number field stores numbers, and null when emptied.
        const is_number = std.mem.eql(u8, props.stringOr(c.element, "type", "text"), "number");
        if (is_number) {
            if (next.items.len == 0) return v.rt.setBinding(b, .null);
            const x = openui.ecma.stringToNumber(next.items);
            if (std.math.isNan(x)) {
                if (!std.mem.eql(u8, next.items, "-") and !std.mem.endsWith(u8, next.items, ".")) return;
                return v.rt.setBinding(b, .{ .string = next.items });
            }
            return v.rt.setBinding(b, .{ .number = x });
        }
        try v.rt.setBinding(b, .{ .string = next.items });
    }

    /// Presses a button: inside a Form, only once every field passes its rules.
    fn press(v: *Viewer, c: render.Focusable) !void {
        if (c.form) |form_key| {
            var arena: std.heap.ArenaAllocator = .init(v.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var valid = true;
            for (v.focusables) |field| {
                if (field.form == null or !std.mem.eql(u8, field.form.?, form_key)) continue;
                const value_prop: []const u8 = switch (field.kind) {
                    .input, .textarea, .select, .radio => "value",
                    .checkbox => "checked",
                    else => continue,
                };
                const rules = try openui.rules.parse(a, props.get(field.element, "rules"));
                const val = switch (props.get(field.element, value_prop)) {
                    .binding => |b| v.rt.bindingValue(b),
                    else => |x| x,
                };
                if (try openui.rules.validate(a, val, rules) != null) valid = false;
            }
            if (!valid) {
                if (!v.submitted.contains(form_key)) try v.submitted.put(v.gpa, try v.gpa.dupe(u8, form_key), {});
                v.setStatus("fix the highlighted fields", .{});
                return;
            }
        }
        const e = c.element;
        const label = props.stringOr(e, "label", props.stringOr(e, "text", ""));
        try v.rt.triggerAction(label, null, props.get(e, "action"));
    }

    /// Notes a host event in the status bar.
    pub fn noteEvent(v: *Viewer, event: *const openui.runtime.ActionEvent) void {
        v.setStatus("→ {s} {s}", .{ event.type, event.human_friendly_message });
    }
};

/// The response so far, as a source reports it.
pub const Snapshot = struct {
    text: []const u8,
    complete: bool,
};

/// A source of response text for `run`: polled every frame.
pub const Source = struct {
    ptr: *anyopaque,
    /// Returns the text received so far and whether the stream is complete.
    poll: *const fn (ptr: *anyopaque, now_ns: i128) Snapshot,
};

/// Runs the viewer full screen until the user quits.
pub fn run(viewer: *Viewer, io: std.Io, source: Source) !void {
    var t = term_mod.Terminal.init();
    try t.enter();
    defer t.leave();
    while (true) {
        const now: i128 = std.Io.Clock.awake.now(io).nanoseconds;
        const got = source.poll(source.ptr, now);
        try viewer.receive(got.text, got.complete);
        const size = t.size();
        const bytes = try viewer.frame(now, size.cols, size.rows);
        try t.write(bytes);
        // ~60 frames per second while anything moves; idle otherwise.
        const timeout: i32 = if (viewer.busy() or !got.complete) 16 else 250;
        var key = t.poll(timeout);
        while (key) |k| {
            if (!try viewer.handleKey(k)) return;
            key = t.poll(0);
        }
    }
}
