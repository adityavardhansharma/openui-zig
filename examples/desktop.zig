//! The desktop showcase: a chat where each answer is a UI that streams in.
//!
//!     zig build run-desktop                         # the showcase playlist
//!     zig build run-desktop -Dprogram=my.oui        # one program
//!
//! Each conversation types its prompt into the composer, sends it, and replays the
//! answer the way a model writes it: token-sized chunks in bursts. The renderer draws
//! it natively with dvui on the Zig wio backend.

const std = @import("std");
const dvui = @import("dvui");
const WioBackend = @import("wio-backend");
const wio = WioBackend.wio;
const openui = @import("openui");
const openui_dvui = @import("openui-dvui");
const intelligent_ui = @import("intelligent-ui");
const ui = @import("openui-ui");
const Rgb = ui.color.Rgb;

const Demo = struct { prompt: []const u8, path: []const u8 };

const playlist = [_]Demo{
    .{ .prompt = "How did Q3 revenue go? Break it down by channel and region.", .path = "examples/programs/dashboard.oui" },
    .{ .prompt = "Plan three days in Kyoto for spring, with a budget.", .path = "examples/programs/trip.oui" },
    .{ .prompt = "Set up a trial for my team. We need about five seats.", .path = "examples/programs/signup.oui" },
    .{ .prompt = "Teach me four Zig ideas with flashcards, then quiz me.", .path = "examples/programs/quiz.oui" },
    .{ .prompt = "Explain binary search with a diagram and Zig code.", .path = "examples/programs/explainer.oui" },
    .{ .prompt = "What's the weather in Lisbon this week?", .path = "examples/programs/weather.oui" },
};

const theme = &ui.color.Theme.dark;

fn dcolor(c: Rgb) dvui.ColorOrGradient {
    return .{ .color = .{ .r = c.r, .g = c.g, .b = c.b } };
}

fn font(size: f32, bold: bool) dvui.Font {
    const f = dvui.Font.theme(.body).withSize(size);
    return if (bold) f.withWeight(.bold) else f;
}

/// Replays a text in bursts every ~70 ms at about `chars_per_s`, like a model stream.
const Replay = struct {
    text: []const u8,
    chars_per_s: f64 = 230,
    prng: std.Random.DefaultPrng = .init(7),
    released: usize = 0,
    next_burst: i128,

    fn poll(self: *Replay, now: i128) []const u8 {
        while (now >= self.next_burst and self.released < self.text.len) {
            const r = self.prng.random();
            const gap = 35 + r.uintLessThan(u64, 80);
            const chars: usize = @intFromFloat(self.chars_per_s * @as(f64, @floatFromInt(gap)) / 1000 * (0.5 + r.float(f64)));
            self.released = @min(self.text.len, self.released + @max(chars, 1));
            self.next_burst += @as(i128, gap) * std.time.ns_per_ms;
        }
        return self.text[0..self.released];
    }
};

/// One conversation: its runtime, renderer, and where it is in its script.
const Session = struct {
    gpa: std.mem.Allocator,
    demo: Demo,
    text: []u8,
    rt: openui.runtime.Runtime,
    renderer: openui_dvui.Renderer,
    pacer: openui.pacer.Pacer = .{},
    replay: Replay,
    started: i128,
    shown: usize = 0,
    finished_at: ?i128 = null,
    event: [160]u8 = undefined,
    event_len: usize = 0,

    const typing_ns = 1400 * std.time.ns_per_ms;
    const thinking_ns = 700 * std.time.ns_per_ms;
    const hold_ns = 6500 * std.time.ns_per_ms;

    fn create(gpa: std.mem.Allocator, io: std.Io, lib: *const openui.library.Library, demo: Demo, now: i128) !*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const text = try std.Io.Dir.cwd().readFileAlloc(io, demo.path, gpa, .limited(1 << 24));
        s.* = .{
            .gpa = gpa,
            .demo = demo,
            .text = text,
            .rt = .init(gpa, lib, .{}),
            .renderer = undefined,
            .replay = .{ .text = text, .next_burst = now + typing_ns + thinking_ns },
            .started = now,
        };
        s.renderer = .init(gpa, &s.rt);
        s.rt.options.on_action = .{ .ptr = @ptrCast(s), .call = onAction };
        return s;
    }

    fn destroy(s: *Session) void {
        s.renderer.deinit();
        s.rt.deinit();
        s.gpa.free(s.text);
        s.gpa.destroy(s);
    }

    fn onAction(ptr: ?*anyopaque, event: *const openui.runtime.ActionEvent) void {
        const s: *Session = @ptrCast(@alignCast(ptr.?));
        const msg = std.fmt.bufPrint(&s.event, "Action: {s} \"{s}\"", .{ event.type, event.human_friendly_message }) catch return;
        s.event_len = msg.len;
    }

    fn sent(s: *const Session, now: i128) bool {
        return now - s.started >= typing_ns;
    }

    /// Advances the stream; returns true while the answer is still arriving.
    fn step(s: *Session, now: i128, dt: u64) !bool {
        if (!s.sent(now)) return true;
        const received = s.replay.poll(now);
        s.pacer.receive(received.len);
        if (received.len == s.text.len) s.pacer.finish();
        const next = s.pacer.advance(received, dt);
        const done = s.pacer.done();
        if (next != s.shown or (done and s.rt.streaming)) {
            s.shown = next;
            try s.rt.update(received[0..s.shown], !done);
        }
        if (done and s.finished_at == null) s.finished_at = now;
        return !done;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    // One program from the command line, or the whole playlist.
    var single: [1]Demo = undefined;
    var demos: []const Demo = &playlist;
    if (args.next()) |path| if (!std.mem.eql(u8, path, "showcase")) {
        single[0] = .{ .prompt = "Show me this.", .path = path };
        demos = &single;
    };

    var lib = try intelligent_ui.load(gpa);
    defer lib.deinit();

    try wio.init(.{ .allocator = gpa, .io = io, .eventFn = wio.EventQueue.eventFn });
    defer wio.deinit();
    var events: wio.EventQueue = .empty;
    defer events.deinit();
    const gl_options: wio.GlOptions = .{ .major_version = 3, .minor_version = 2, .profile = .core };
    var window = try wio.Window.create(.{
        .event_fn_data = &events,
        .title = "OpenZigUI",
        .size = .{ .width = 1240, .height = 940 },
        .scale = 1,
        .gl_options = gl_options,
    });
    defer window.destroy();
    var context = try window.glCreateContext(.{ .options = gl_options });
    window.glMakeContextCurrent(context);
    defer context.destroy();
    window.glSwapInterval(1);
    var gl = try dvui.render_backend.init(gpa, wio.glGetProcAddress, "150");
    defer gl.deinit();
    var backend = try WioBackend.init(.{ .io = io, .window = window });
    defer backend.deinit();
    var open = true;
    var win = try dvui.Window.init(@src(), gpa, backend.backend(&gl), .{ .open_flag = &open });
    defer win.deinit();
    win.theme = dvui.Theme.builtin.adwaita_dark;

    var index: usize = 0;
    var last: i128 = std.Io.Clock.awake.now(io).nanoseconds;
    var session = try Session.create(gpa, io, &lib, demos[index], last);
    defer session.destroy();
    var scroll: dvui.ScrollInfo = .{};
    const t0 = last;

    while (open) {
        wio.update();
        while (events.pop()) |event| _ = try backend.addEvent(&win, event);
        const now: i128 = std.Io.Clock.awake.now(io).nanoseconds;
        const dt: u64 = @intCast(now - last);
        last = now;

        const streaming = try session.step(now, dt);
        // After a pause on the finished answer, the next conversation starts.
        var advance = false;
        if (session.finished_at) |f| if (now - f > Session.hold_ns and demos.len > 1) {
            advance = true;
        };

        const nstime = win.beginWait(true);
        try win.begin(nstime);
        gl.clear();
        const time_s = @as(f64, @floatFromInt(now - t0)) / std.time.ns_per_s;
        {
            var page = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = dcolor(theme.canvas) });
            defer page.deinit();
            if (header(index, demos.len)) advance = true;
            {
                var area = dvui.scrollArea(@src(), .{ .scroll_info = &scroll }, .{ .expand = .both, .background = false });
                defer area.deinit();
                var column = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(1000), .gravity_x = 0.5, .padding = .{ .x = 32, .y = 24, .w = 32, .h = 40 } });
                defer column.deinit();
                conversation(session, now, time_s);
                try session.renderer.draw(time_s);
            }
            composer(session, now);
        }
        // Follow the growing answer with a smooth scroll.
        if (streaming) {
            const target = scroll.scrollMax(.vertical);
            scroll.viewport.y += (target - scroll.viewport.y) * 0.18;
        }
        const end_micros = try win.end(.{});
        window.glSwapBuffers();
        const busy = streaming or session.renderer.busy() or session.finished_at != null;
        backend.waitEventTimeout(if (busy) 16_000 else win.waitTime(end_micros));

        if (advance) {
            index = (index + 1) % demos.len;
            session.destroy();
            session = try Session.create(gpa, io, &lib, demos[index], now);
            scroll = .{};
        }
    }
}

/// The top bar; returns true when "Next" is pressed.
fn header(index: usize, count: usize) bool {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = dcolor(theme.surface), .padding = .{ .x = 28, .y = 14, .w = 28, .h = 14 } });
    defer bar.deinit();
    {
        // The mark: a rounded square in the accent color.
        var mark = dvui.box(@src(), .{}, .{ .background = true, .color_fill = dcolor(theme.primary), .corners = dvui.CornerRect.all(6), .min_size_content = .{ .w = 18, .h = 18 }, .margin = .{ .w = 10 }, .gravity_y = 0.5 });
        mark.deinit();
    }
    dvui.labelNoFmt(@src(), "OpenZigUI", .{}, .{ .font = font(19, true), .color_text = dcolor(theme.ink), .gravity_y = 0.5 });
    dvui.labelNoFmt(@src(), "OpenUI Lang, streamed and rendered natively in Zig", .{}, .{ .font = font(13.5, false), .color_text = dcolor(theme.muted), .gravity_y = 0.5, .margin = .{ .x = 10 } });
    _ = dvui.spacer(@src(), .{ .expand = .horizontal });
    pill("dvui · wio · OpenGL", theme.secondary);
    var buf: [16]u8 = undefined;
    pill(std.fmt.bufPrint(&buf, "{d} / {d}", .{ index + 1, count }) catch "", theme.primary);
    return count > 1 and dvui.button(@src(), "Next", .{}, .{ .font = font(13.5, true), .color_fill = dcolor(theme.surface_soft), .color_text = dcolor(theme.ink), .corners = dvui.CornerRect.all(10), .margin = .{ .x = 10 }, .gravity_y = 0.5 });
}

fn pill(text: []const u8, c: Rgb) void {
    var box = dvui.box(@src(), .{}, .{ .background = true, .color_fill = dcolor(Rgb.mix(theme.surface, c, 0.16)), .corners = dvui.CornerRect.all(100), .padding = .{ .x = 12, .y = 4, .w = 12, .h = 4 }, .margin = .{ .x = 8 }, .gravity_y = 0.5, .id_extra = std.hash.Wyhash.hash(0, text) });
    defer box.deinit();
    dvui.labelNoFmt(@src(), text, .{}, .{ .font = font(12.5, true), .color_text = dcolor(c), .padding = .{} });
}

/// The user's bubble and the assistant's status line.
fn conversation(s: *Session, now: i128, time_s: f64) void {
    if (!s.sent(now)) return;
    {
        var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 22 } });
        defer line.deinit();
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });
        var bubble = dvui.box(@src(), .{}, .{ .background = true, .color_fill = dcolor(Rgb.mix(theme.canvas, theme.primary, 0.22)), .corners = .{ .tl = .round(18), .tr = .round(18), .bl = .round(18), .br = .round(4) }, .padding = .{ .x = 18, .y = 12, .w = 18, .h = 12 }, .max_size_content = .width(560) });
        defer bubble.deinit();
        var tl = dvui.textLayout(@src(), .{}, .{ .background = false, .padding = .{} });
        tl.addText(s.demo.prompt, .{ .font = font(15.5, false), .color_text = dcolor(theme.ink) });
        tl.deinit();
    }
    var line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 18 } });
    defer line.deinit();
    {
        var avatar = dvui.box(@src(), .{}, .{ .background = true, .color_fill = dcolor(theme.primary), .corners = dvui.CornerRect.all(100), .min_size_content = .{ .w = 30, .h = 30 }, .gravity_y = 0.5 });
        defer avatar.deinit();
        dvui.labelNoFmt(@src(), "Z", .{}, .{ .font = font(15, true), .color_text = dcolor(theme.primary_ink), .gravity_x = 0.5, .gravity_y = 0.5 });
    }
    dvui.labelNoFmt(@src(), "OpenZigUI", .{}, .{ .font = font(14.5, true), .color_text = dcolor(theme.ink), .gravity_y = 0.5, .margin = .{ .x = 10 } });
    var buf: [128]u8 = undefined;
    const kb = @as(f64, @floatFromInt(s.shown)) / 1024;
    const statements = s.rt.result.statement_count;
    if (s.finished_at) |f| {
        const secs = @as(f64, @floatFromInt(f - s.started - Session.typing_ns)) / std.time.ns_per_s;
        const msg = std.fmt.bufPrint(&buf, "Rendered in {d:.1} s · {d:.1} KB · {d} statements", .{ secs, kb, statements }) catch "";
        dvui.labelNoFmt(@src(), msg, .{}, .{ .font = font(13, false), .color_text = dcolor(theme.success), .gravity_y = 0.5 });
    } else {
        const pulse: f32 = @floatCast(0.45 + 0.55 * (0.5 + 0.5 * @sin(time_s * 6)));
        const msg = if (s.shown == 0)
            "Thinking…"
        else
            std.fmt.bufPrint(&buf, "Generating · {d:.1} KB · {d} statements", .{ kb, statements }) catch "";
        dvui.labelNoFmt(@src(), msg, .{}, .{ .font = font(13, false), .color_text = dcolor(Rgb.mix(theme.muted, theme.primary, pulse)), .gravity_y = 0.5 });
    }
    if (s.event_len > 0) {
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });
        dvui.labelNoFmt(@src(), s.event[0..s.event_len], .{}, .{ .font = font(12.5, false), .color_text = dcolor(theme.info), .gravity_y = 0.5 });
    }
}

/// The message box at the bottom, typing the next prompt.
fn composer(s: *Session, now: i128) void {
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = dcolor(theme.canvas), .padding = .{ .x = 32, .y = 14, .w = 32, .h = 20 } });
    defer bar.deinit();
    var field = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(1000), .gravity_x = 0.5, .background = true, .color_fill = dcolor(theme.surface), .border = dvui.Rect.all(1), .color_border = dcolor(theme.border), .corners = dvui.CornerRect.all(16), .padding = .{ .x = 18, .y = 12, .w = 10, .h = 12 } });
    defer field.deinit();
    const typed_frac = @min(1.0, @as(f64, @floatFromInt(now - s.started)) / @as(f64, @floatFromInt(Session.typing_ns)));
    const typing = !s.sent(now);
    var n: usize = @intFromFloat(@as(f64, @floatFromInt(s.demo.prompt.len)) * typed_frac);
    while (n < s.demo.prompt.len and n > 0 and s.demo.prompt[n] & 0xC0 == 0x80) n += 1;
    const text = if (typing) s.demo.prompt[0..n] else "";
    if (typing) {
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .background = false, .padding = .{}, .gravity_y = 0.5 });
        tl.addText(text, .{ .font = font(15, false), .color_text = dcolor(theme.ink) });
        tl.addText("|", .{ .font = font(15, false), .color_text = dcolor(theme.primary) });
        tl.deinit();
    } else {
        dvui.labelNoFmt(@src(), "Ask for any interface…", .{}, .{ .expand = .horizontal, .font = font(15, false), .color_text = dcolor(theme.muted), .gravity_y = 0.5 });
    }
    var send = dvui.box(@src(), .{}, .{ .background = true, .color_fill = dcolor(if (typing) theme.primary else theme.surface_soft), .corners = dvui.CornerRect.all(10), .padding = .{ .x = 14, .y = 6, .w = 14, .h = 6 }, .gravity_y = 0.5 });
    defer send.deinit();
    dvui.labelNoFmt(@src(), "Send", .{}, .{ .font = font(13.5, true), .color_text = dcolor(if (typing) theme.primary_ink else theme.muted), .padding = .{} });
}
