//! Keyed animation state for streaming UIs.
//!
//! While a response streams, the page is re-parsed and re-evaluated many times a
//! second. Values that change (a chart bar whose data just arrived, a metric that was
//! computed from a half-written list) should glide to their new value instead of
//! jumping, and a component that just appeared should ease in. `Motion` keeps that
//! state by stable element key, so it survives every re-parse, and forgets keys that are
//! no longer drawn.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Motion = struct {
    gpa: Allocator,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    /// The current frame's time, in seconds since the motion started.
    now: f64 = 0,
    /// The time of the previous frame.
    last: f64 = 0,
    frame: u64 = 0,
    /// Seconds for a value to cover ~95% of the way to its target.
    settle: f64 = 0.35,
    /// Something moved or appeared during the current frame.
    moving: bool = false,

    const Entry = struct {
        value: f64,
        born: f64,
        seen: u64,
    };

    pub fn init(gpa: Allocator) Motion {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Motion) void {
        var it = m.entries.keyIterator();
        while (it.next()) |k| m.gpa.free(k.*);
        m.entries.deinit(m.gpa);
        m.* = undefined;
    }

    /// Starts a frame at `now` seconds.
    pub fn begin(m: *Motion, now: f64) void {
        m.last = if (m.frame == 0) now else m.now;
        m.now = now;
        m.frame += 1;
        m.moving = false;
    }

    /// Ends a frame: entries not used this frame or the previous one are dropped.
    pub fn end(m: *Motion) void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(m.gpa);
        var it = m.entries.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.seen + 1 < m.frame) stale.append(m.gpa, e.key_ptr.*) catch return;
        }
        for (stale.items) |k| {
            _ = m.entries.remove(k);
            m.gpa.free(k);
        }
    }

    fn entry(m: *Motion, key: []const u8, initial: f64) *Entry {
        const gop = m.entries.getOrPut(m.gpa, key) catch return &dummy;
        if (!gop.found_existing) {
            gop.key_ptr.* = m.gpa.dupe(u8, key) catch {
                _ = m.entries.remove(key);
                return &dummy;
            };
            gop.value_ptr.* = .{ .value = initial, .born = m.now, .seen = m.frame };
        }
        gop.value_ptr.seen = m.frame;
        return gop.value_ptr;
    }

    var dummy: Entry = .{ .value = 0, .born = 0, .seen = 0 };

    /// The displayed value for `key`, moved toward `target` with critically damped
    /// smoothing. A new key starts at `from` (0 makes bars grow in).
    pub fn value(m: *Motion, key: []const u8, target: f64, from: f64) f64 {
        const e = m.entry(key, from);
        const dt = @max(0, m.now - m.last);
        // exp(-3) ~ 5% left after `settle` seconds.
        const k = 1 - @exp(-3 * dt / m.settle);
        e.value += (target - e.value) * k;
        if (@abs(target - e.value) < 1e-4 * @max(1, @abs(target))) e.value = target else m.moving = true;
        return e.value;
    }

    /// How far a component that first appeared under `key` is through its entrance,
    /// from 0 to 1, over `duration` seconds with an ease-out curve.
    pub fn appear(m: *Motion, key: []const u8, duration: f64) f64 {
        const e = m.entry(key, 0);
        const t = std.math.clamp((m.now - e.born) / duration, 0, 1);
        if (t < 1) m.moving = true;
        return 1 - (1 - t) * (1 - t) * (1 - t);
    }

    /// Like `appear`, but the entrance starts `delay` seconds after the key first
    /// appeared: items that arrive together (a row of cards) come in one after another.
    pub fn appearAfter(m: *Motion, key: []const u8, duration: f64, delay: f64) f64 {
        const e = m.entry(key, 0);
        const t = std.math.clamp((m.now - e.born - delay) / duration, 0, 1);
        if (t < 1) m.moving = true;
        return 1 - (1 - t) * (1 - t) * (1 - t);
    }

    /// True when something moved or appeared during the last frame. A host can stop
    /// redrawing (and idle) while it is false and nothing else changed.
    pub fn busy(m: *const Motion) bool {
        return m.moving;
    }
};

test "values glide to their targets and new keys start where told" {
    var m: Motion = .init(std.testing.allocator);
    defer m.deinit();
    var t: f64 = 0;
    var v: f64 = 0;
    for (0..60) |_| {
        m.begin(t);
        v = m.value("bar/0", 10, 0);
        m.end();
        t += 1.0 / 60.0;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 10), v, 0.01);
    for (0..60) |_| {
        m.begin(t);
        _ = m.value("bar/0", 10, 0);
        m.end();
        t += 1.0 / 60.0;
    }
    try std.testing.expect(!m.busy()); // settled: the host may idle
    m.begin(t);
    try std.testing.expect(m.appear("card", 0.3) < 0.1);
    m.end();
}

test "keys not drawn are forgotten" {
    var m: Motion = .init(std.testing.allocator);
    defer m.deinit();
    m.begin(0);
    _ = m.value("a", 1, 0);
    m.end();
    m.begin(0.1);
    m.end();
    m.begin(0.2);
    m.end();
    try std.testing.expect(!m.entries.contains("a"));
}
