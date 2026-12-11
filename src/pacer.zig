//! Paces the visual reveal of a streamed response (language.md, section 10: a client
//! MAY pace the reveal, as long as parsing follows section 4).
//!
//! Models and networks deliver text in bursts: nothing for 200 ms, then 400 characters
//! at once. Fed straight to the screen, a burst makes the page jump. The pacer releases
//! text at a steady rate instead: whenever new text arrives, the backlog is scheduled to
//! be fully shown within `catch_up_ns`, at a constant speed (never below `base_rate`).
//! So the reveal is smooth, it never falls more than `catch_up_ns` behind the network,
//! and when the stream ends the remainder drains just as quickly. The pacer only decides how much of the received
//! text to show; the parser sees a prefix of it, so streaming still equals parsing.

const std = @import("std");

pub const Pacer = struct {
    /// Characters per second when there is no backlog.
    base_rate: f64 = 240,
    /// How long a backlog takes to drain, at most.
    catch_up_ns: u64 = 450 * std.time.ns_per_ms,
    /// Bytes received so far.
    received: usize = 0,
    /// Bytes released so far (always on a UTF-8 boundary).
    released: usize = 0,
    /// Fractional progress carried between ticks.
    carry: f64 = 0,
    /// Time left until the current backlog should be fully shown.
    time_left_ns: u64 = 0,
    finished: bool = false,

    /// Records that the received text is now `len` bytes long.
    pub fn receive(p: *Pacer, len: usize) void {
        if (len <= p.received) return;
        p.received = len;
        // New text: the whole backlog should be on screen within `catch_up_ns`.
        p.time_left_ns = p.catch_up_ns;
    }

    /// The stream ended; the rest drains at catch-up speed.
    pub fn finish(p: *Pacer) void {
        p.finished = true;
    }

    /// Starts a new stream.
    pub fn reset(p: *Pacer) void {
        p.* = .{ .base_rate = p.base_rate, .catch_up_ns = p.catch_up_ns };
    }

    /// True when everything received has been released.
    pub fn caughtUp(p: *const Pacer) bool {
        return p.released >= p.received;
    }

    /// True when the stream ended and all of it is shown.
    pub fn done(p: *const Pacer) bool {
        return p.finished and p.caughtUp();
    }

    /// Advances by `dt_ns` and returns how many bytes of `text` to show. `text` is the
    /// received text (for UTF-8 boundaries).
    pub fn advance(p: *Pacer, text: []const u8, dt_ns: u64) usize {
        p.receive(text.len);
        const backlog: f64 = @floatFromInt(p.received - p.released);
        if (backlog <= 0) return p.released;
        const dt = @as(f64, @floatFromInt(dt_ns)) / std.time.ns_per_s;
        // A steady rate that shows the backlog by its deadline, never slower than base.
        const left = @as(f64, @floatFromInt(@max(p.time_left_ns, dt_ns))) / std.time.ns_per_s;
        const rate = @max(p.base_rate, backlog / left);
        p.time_left_ns -|= dt_ns;
        p.carry += rate * dt;
        const whole: usize = @intFromFloat(@floor(p.carry));
        if (whole == 0) return p.released;
        p.carry -= @floatFromInt(whole);
        var next = @min(p.received, p.released + whole);
        // Never split a UTF-8 sequence.
        while (next < text.len and next > 0 and text[next] & 0xC0 == 0x80) next += 1;
        p.released = @min(next, p.received);
        return p.released;
    }
};

test "a burst drains smoothly, within the catch-up time" {
    var p: Pacer = .{};
    const text: [400]u8 = @splat('x');
    p.receive(text.len);
    var shown: usize = 0;
    var frames: usize = 0;
    while (shown < text.len) : (frames += 1) {
        const next = p.advance(&text, 16 * std.time.ns_per_ms);
        try std.testing.expect(next >= shown);
        shown = next;
    }
    // About 450 ms at 60 frames per second, and never all at once.
    try std.testing.expect(frames > 8);
    try std.testing.expect(frames < 40);
}

test "never splits a UTF-8 character" {
    var p: Pacer = .{ .base_rate = 60 };
    const text = "ééééé";
    while (!p.caughtUp()) {
        const n = p.advance(text, 16 * std.time.ns_per_ms);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text[0..n]));
    }
}
