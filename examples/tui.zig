//! Streams an OpenUI Lang program into the terminal viewer, the way a model would write
//! it: token-sized chunks in bursts, with pauses.
//!
//!     zig build run-tui -- examples/programs/weather.oui
//!     cat program.oui | zig build run-tui -- -      (from stdin, as it arrives)

const std = @import("std");
const openui = @import("openui");
const tui = @import("openui-tui");
const intelligent_ui = @import("intelligent-ui");

/// Replays a text at about `chars_per_s`, in bursts every ~70 ms, like a model stream.
const Replay = struct {
    text: []const u8,
    chars_per_s: f64 = 260,
    prng: std.Random.DefaultPrng = .init(42),
    released: usize = 0,
    /// When the next burst arrives; null until the first poll.
    next_burst: ?i128 = null,

    fn poll(ptr: *anyopaque, now: i128) tui.viewer.Snapshot {
        const self: *Replay = @ptrCast(@alignCast(ptr));
        // A moment of "thinking" before the first token.
        if (self.next_burst == null) self.next_burst = now + 400 * std.time.ns_per_ms;
        while (now >= self.next_burst.? and self.released < self.text.len) {
            const r = self.prng.random();
            const gap = 40 + r.uintLessThan(u64, 90);
            const chars: usize = @intFromFloat(self.chars_per_s * @as(f64, @floatFromInt(gap)) / 1000 * (0.6 + r.float(f64)));
            self.released = @min(self.text.len, self.released + @max(chars, 1));
            self.next_burst.? += @as(i128, gap) * std.time.ns_per_ms;
        }
        return .{ .text = self.text[0..self.released], .complete = self.released == self.text.len };
    }
};

fn onAction(ptr: ?*anyopaque, event: *const openui.runtime.ActionEvent) void {
    const viewer: *tui.viewer.Viewer = @ptrCast(@alignCast(ptr.?));
    viewer.noteEvent(event);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse "examples/programs/weather.oui";
    const text = if (std.mem.eql(u8, path, "-"))
        try readAllStdin(gpa, io)
    else
        try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 24));
    defer gpa.free(text);

    var lib = try intelligent_ui.load(gpa);
    defer lib.deinit();
    var viewer: tui.viewer.Viewer = .init(gpa, &lib, .{ .title = std.fs.path.basename(path) });
    defer viewer.deinit();
    viewer.rt.options.on_action = .{ .ptr = @ptrCast(&viewer), .call = onAction };

    var replay: Replay = .{ .text = text };
    try tui.viewer.run(&viewer, io, .{ .ptr = @ptrCast(&replay), .poll = Replay.poll });
}

fn readAllStdin(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var buf: [4096]u8 = undefined;
    var r = std.Io.File.stdin().reader(io, &buf);
    return r.interface.allocRemaining(gpa, .limited(1 << 24));
}
