//! The terminal: raw mode, the alternate screen, the window size, and input decoding.
//! POSIX terminals only (Linux, macOS, BSD); everything goes through `std.posix`.

const std = @import("std");
const posix = std.posix;

pub const Key = union(enum) {
    /// A printable character (UTF-8 encoded).
    char: [4]u8,
    enter,
    tab,
    back_tab,
    backspace,
    delete,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    scroll_up,
    scroll_down,
    ctrl: u8,

    pub fn text(k: *const Key) []const u8 {
        const len = std.unicode.utf8ByteSequenceLength(k.char[0]) catch 1;
        return k.char[0..len];
    }
};

pub const Size = struct { cols: u16, rows: u16 };

pub const Terminal = struct {
    in_fd: posix.fd_t,
    out_fd: posix.fd_t,
    original: ?posix.termios = null,
    pending: [64]u8 = undefined,
    pending_len: usize = 0,

    pub fn init() Terminal {
        return .{ .in_fd = posix.STDIN_FILENO, .out_fd = posix.STDOUT_FILENO };
    }

    /// Raw mode, alternate screen, hidden cursor, mouse wheel reporting.
    pub fn enter(t: *Terminal) !void {
        const original = try posix.tcgetattr(t.in_fd);
        t.original = original;
        var raw = original;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(posix.V.MIN)] = 0;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        try posix.tcsetattr(t.in_fd, .FLUSH, raw);
        try t.write("\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h\x1b[2J");
    }

    /// Restores everything `enter` changed.
    pub fn leave(t: *Terminal) void {
        t.write("\x1b[?1006l\x1b[?1000l\x1b[0m\x1b[?25h\x1b[?1049l") catch {};
        if (t.original) |o| posix.tcsetattr(t.in_fd, .FLUSH, o) catch {};
        t.original = null;
    }

    pub fn write(t: *Terminal, bytes: []const u8) error{WriteFailed}!void {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = posix.system.write(t.out_fd, rest.ptr, rest.len);
            switch (posix.errno(rc)) {
                .SUCCESS => rest = rest[@intCast(rc)..],
                .INTR, .AGAIN => continue,
                else => return error.WriteFailed,
            }
        }
    }

    pub fn size(t: *const Terminal) Size {
        var ws: posix.winsize = undefined;
        const rc = posix.system.ioctl(t.out_fd, posix.T.IOCGWINSZ, @intFromPtr(&ws));
        if (posix.errno(rc) != .SUCCESS or ws.col == 0) return .{ .cols = 80, .rows = 24 };
        return .{ .cols = ws.col, .rows = ws.row };
    }

    /// Waits up to `timeout_ms` for input; returns the next key, if any.
    pub fn poll(t: *Terminal, timeout_ms: i32) ?Key {
        if (t.pending_len == 0) {
            var fds = [_]posix.pollfd{.{ .fd = t.in_fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, timeout_ms) catch return null;
            if (ready == 0) return null;
            const n = posix.read(t.in_fd, &t.pending) catch return null;
            t.pending_len = n;
            if (n == 0) return null;
        }
        const parsed = decode(t.pending[0..t.pending_len]);
        const used = @max(parsed.len, 1);
        std.mem.copyForwards(u8, t.pending[0 .. t.pending_len - used], t.pending[used..t.pending_len]);
        t.pending_len -= used;
        return parsed.key;
    }
};

const Decoded = struct { key: ?Key, len: usize };

/// Decodes one key from the start of `b`.
pub fn decode(b: []const u8) Decoded {
    if (b.len == 0) return .{ .key = null, .len = 0 };
    const c = b[0];
    switch (c) {
        '\r', '\n' => return .{ .key = .enter, .len = 1 },
        '\t' => return .{ .key = .tab, .len = 1 },
        0x7f, 0x08 => return .{ .key = .backspace, .len = 1 },
        0x1b => {
            if (b.len == 1) return .{ .key = .escape, .len = 1 };
            if (b[1] != '[' and b[1] != 'O') return .{ .key = .escape, .len = 1 };
            // SGR mouse: ESC [ < button ; x ; y (M|m)
            if (b.len > 2 and b[2] == '<') {
                var end: usize = 3;
                while (end < b.len and b[end] != 'M' and b[end] != 'm') end += 1;
                const btn = std.fmt.parseInt(u16, b[3 .. std.mem.indexOfScalarPos(u8, b, 3, ';') orelse end], 10) catch 0;
                const key: ?Key = if (btn == 64) .scroll_up else if (btn == 65) .scroll_down else null;
                return .{ .key = key, .len = @min(end + 1, b.len) };
            }
            var end: usize = 2;
            while (end < b.len and !(b[end] >= 0x40 and b[end] <= 0x7e)) end += 1;
            if (end >= b.len) return .{ .key = .escape, .len = b.len };
            const seq = b[2 .. end + 1];
            const key: ?Key = if (std.mem.eql(u8, seq, "A"))
                .up
            else if (std.mem.eql(u8, seq, "B"))
                .down
            else if (std.mem.eql(u8, seq, "C"))
                .right
            else if (std.mem.eql(u8, seq, "D"))
                .left
            else if (std.mem.eql(u8, seq, "H") or std.mem.eql(u8, seq, "1~"))
                .home
            else if (std.mem.eql(u8, seq, "F") or std.mem.eql(u8, seq, "4~"))
                .end
            else if (std.mem.eql(u8, seq, "Z"))
                .back_tab
            else if (std.mem.eql(u8, seq, "3~"))
                .delete
            else if (std.mem.eql(u8, seq, "5~"))
                .page_up
            else if (std.mem.eql(u8, seq, "6~"))
                .page_down
            else
                null;
            return .{ .key = key, .len = end + 1 };
        },
        else => {},
    }
    if (c < 0x20) return .{ .key = .{ .ctrl = c + 'a' - 1 }, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(c) catch return .{ .key = null, .len = 1 };
    if (len > b.len) return .{ .key = null, .len = b.len };
    var k: [4]u8 = @splat(0);
    @memcpy(k[0..len], b[0..len]);
    return .{ .key = .{ .char = k }, .len = len };
}

test "key decoding" {
    try std.testing.expectEqual(Key.up, decode("\x1b[A").key.?);
    try std.testing.expectEqual(Key.back_tab, decode("\x1b[Z").key.?);
    try std.testing.expectEqual(Key.scroll_down, decode("\x1b[<65;10;5M").key.?);
    try std.testing.expectEqual(@as(u8, 'c'), decode("\x03").key.?.ctrl);
    const k = decode("é").key.?;
    try std.testing.expectEqualStrings("é", k.text());
}
