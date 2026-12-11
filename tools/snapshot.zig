//! Renders an OpenUI program in the terminal renderer and prints the final screen.
//!
//!     openui-snapshot <program.oui> [cols] [rows] [--plain]
//!
//! With `--plain` the screen is printed as text without colors (for diffs and tests).

const std = @import("std");
const tui = @import("openui-tui");
const intelligent_ui = @import("intelligent-ui");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.Usage;
    var cols: u16 = 100;
    var rows: u16 = 40;
    var plain = false;
    var n: usize = 0;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--plain")) {
            plain = true;
            continue;
        }
        const v = try std.fmt.parseInt(u16, a, 10);
        if (n == 0) cols = v else rows = v;
        n += 1;
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 24));
    defer gpa.free(text);

    var lib = try intelligent_ui.load(gpa);
    defer lib.deinit();
    var viewer: tui.viewer.Viewer = .init(gpa, &lib, .{ .title = std.fs.path.basename(path) });
    defer viewer.deinit();
    viewer.follow = false;
    try viewer.receive(text, true);
    // Run long enough for the pacer to drain and the animations to settle.
    var t: i128 = 0;
    var frames: usize = 0;
    while (frames < 600) : (frames += 1) {
        _ = try viewer.frame(t, cols, rows);
        t += 16 * std.time.ns_per_ms;
        if (!viewer.busy() and frames > 30) break;
    }
    viewer.scroll = 0;
    viewer.follow = false;
    _ = try viewer.frame(t, cols, rows);

    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    const w = &out.interface;
    const s = &viewer.screen;
    for (0..s.rows) |y| {
        var last: ?tui.screen.Cell = null;
        for (0..s.cols) |x| {
            const c = s.front[y * s.cols + x];
            if (c.len == 0) continue;
            if (!plain and (last == null or !last.?.fg.eql(c.fg) or !last.?.bg.eql(c.bg) or @as(u8, @bitCast(last.?.attrs)) != @as(u8, @bitCast(c.attrs)))) {
                try w.print("\x1b[0;{s}38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{ if (c.attrs.bold) "1;" else "", c.fg.r, c.fg.g, c.fg.b, c.bg.r, c.bg.g, c.bg.b });
                last = c;
            }
            try w.writeAll(c.bytes[0..c.len]);
        }
        try w.writeAll(if (plain) "\n" else "\x1b[0m\n");
    }
    try w.flush();
}
