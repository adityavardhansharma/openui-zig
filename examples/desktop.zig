//! Streams an OpenUI Lang program into a native desktop window, the way a model would
//! write it: token-sized chunks in bursts.
//!
//!     zig build run-desktop -Dprogram=examples/programs/weather.oui
//!
//! dvui draws the window on the Zig `wio` backend (OpenGL); the only C is font
//! rasterization and image decoding.

const std = @import("std");
const dvui = @import("dvui");
const WioBackend = @import("wio-backend");
const wio = WioBackend.wio;
const openui = @import("openui");
const openui_dvui = @import("openui-dvui");
const intelligent_ui = @import("intelligent-ui");

/// Replays a text in bursts every ~70 ms at about `chars_per_s`, like a model stream.
const Replay = struct {
    text: []const u8,
    chars_per_s: f64 = 260,
    prng: std.Random.DefaultPrng = .init(42),
    released: usize = 0,
    next_burst: ?i128 = null,

    fn poll(self: *Replay, now: i128) []const u8 {
        if (self.next_burst == null) self.next_burst = now + 600 * std.time.ns_per_ms;
        while (now >= self.next_burst.? and self.released < self.text.len) {
            const r = self.prng.random();
            const gap = 40 + r.uintLessThan(u64, 90);
            const chars: usize = @intFromFloat(self.chars_per_s * @as(f64, @floatFromInt(gap)) / 1000 * (0.6 + r.float(f64)));
            self.released = @min(self.text.len, self.released + @max(chars, 1));
            self.next_burst.? += @as(i128, gap) * std.time.ns_per_ms;
        }
        return self.text[0..self.released];
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse "examples/programs/weather.oui";
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 24));
    defer gpa.free(text);

    var lib = try intelligent_ui.load(gpa);
    defer lib.deinit();
    var rt: openui.runtime.Runtime = .init(gpa, &lib, .{});
    defer rt.deinit();
    var renderer: openui_dvui.Renderer = .init(gpa, &rt);
    defer renderer.deinit();
    var pacer: openui.pacer.Pacer = .{};
    var replay: Replay = .{ .text = text };

    try wio.init(.{ .allocator = gpa, .io = io, .eventFn = wio.EventQueue.eventFn });
    defer wio.deinit();
    var events: wio.EventQueue = .empty;
    defer events.deinit();
    const gl_options: wio.GlOptions = .{ .major_version = 3, .minor_version = 2, .profile = .core };
    var window = try wio.Window.create(.{
        .event_fn_data = &events,
        .title = "OpenZigUI",
        .size = .{ .width = 1100, .height = 820 },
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

    const start: i128 = std.Io.Clock.awake.now(io).nanoseconds;
    var last = start;
    var shown: usize = 0;
    while (open) {
        wio.update();
        while (events.pop()) |event| _ = try backend.addEvent(&win, event);
        const now: i128 = std.Io.Clock.awake.now(io).nanoseconds;
        const dt: u64 = @intCast(now - last);
        last = now;

        // Stream: the model's text arrives in bursts; the pacer reveals it smoothly.
        const received = replay.poll(now);
        pacer.receive(received.len);
        if (received.len == text.len) pacer.finish();
        const next = pacer.advance(received, dt);
        const done = pacer.done();
        if (next != shown or (done and rt.streaming)) {
            shown = next;
            try rt.update(received[0..shown], !done);
        }

        const nstime = win.beginWait(true);
        try win.begin(nstime);
        gl.clear();
        {
            var page = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = .{ .r = 0x0d, .g = 0x11, .b = 0x17 } } });
            defer page.deinit();
            var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
            defer scroll.deinit();
            var column = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(920), .gravity_x = 0.5, .padding = dvui.Rect.all(28) });
            defer column.deinit();
            try renderer.draw(@as(f64, @floatFromInt(now - start)) / std.time.ns_per_s);
        }
        // Keep ~60 fps while streaming or animating; sleep until input otherwise.
        const busy = !pacer.done() or rt.streaming or renderer.busy();
        const end_micros = try win.end(.{});
        window.glSwapBuffers();
        backend.waitEventTimeout(if (busy) 16_000 else win.waitTime(end_micros));
    }
}
