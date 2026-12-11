//! Colors: the theme, the chart palette, and CSS color parsing for `Color` props.
//!
//! A `Color` prop is any CSS color the model writes: a theme token (`"success"`), a name
//! (`"teal"`), hex (`"#0ea5e9"`), or `rgb()` and `hsl()`. Unknown colors fall back to
//! the text color, so a typo never hides content.

const std = @import("std");

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn hex(v: u24) Rgb {
        return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
    }

    /// Linear interpolation from `a` to `b` by `t` in [0, 1].
    pub fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
        const k = std.math.clamp(t, 0, 1);
        const lerp = struct {
            fn f(x: u8, y: u8, w: f32) u8 {
                const v = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(y)) - @as(f32, @floatFromInt(x))) * w;
                return @intFromFloat(std.math.clamp(@round(v), 0, 255));
            }
        }.f;
        return .{ .r = lerp(a.r, b.r, k), .g = lerp(a.g, b.g, k), .b = lerp(a.b, b.b, k) };
    }

    pub fn eql(a: Rgb, b: Rgb) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }
};

/// The palette both renderers draw with. Dark by default: generative UI is mostly seen in
/// chat apps at night, and it makes charts glow.
pub const Theme = struct {
    canvas: Rgb,
    surface: Rgb,
    surface_soft: Rgb,
    border: Rgb,
    ink: Rgb,
    secondary: Rgb,
    muted: Rgb,
    primary: Rgb,
    primary_ink: Rgb,
    success: Rgb,
    warning: Rgb,
    danger: Rgb,
    info: Rgb,
    purple: Rgb,
    pink: Rgb,
    /// Series colors for charts, in order.
    series: [8]Rgb,

    pub const dark: Theme = .{
        .canvas = .hex(0x0d1117),
        .surface = .hex(0x161b22),
        .surface_soft = .hex(0x1c2330),
        .border = .hex(0x30363d),
        .ink = .hex(0xe6edf3),
        .secondary = .hex(0xadbac7),
        .muted = .hex(0x7d8590),
        .primary = .hex(0x7c9cff),
        .primary_ink = .hex(0x0d1117),
        .success = .hex(0x56d364),
        .warning = .hex(0xe3b341),
        .danger = .hex(0xff7b72),
        .info = .hex(0x58a6ff),
        .purple = .hex(0xbc8cff),
        .pink = .hex(0xff7eb6),
        .series = .{ .hex(0x7c9cff), .hex(0x3dd6c6), .hex(0xffb454), .hex(0xff7eb6), .hex(0xbc8cff), .hex(0x56d364), .hex(0xff7b72), .hex(0x79c0ff) },
    };

    pub const light: Theme = .{
        .canvas = .hex(0xfcfcfd),
        .surface = .hex(0xffffff),
        .surface_soft = .hex(0xf3f4f6),
        .border = .hex(0xd8dce1),
        .ink = .hex(0x18181b),
        .secondary = .hex(0x52525b),
        .muted = .hex(0x8b8d94),
        .primary = .hex(0x4f6bed),
        .primary_ink = .hex(0xffffff),
        .success = .hex(0x1a7f37),
        .warning = .hex(0x9a6700),
        .danger = .hex(0xcf222e),
        .info = .hex(0x0969da),
        .purple = .hex(0x8250df),
        .pink = .hex(0xbf3989),
        .series = .{ .hex(0x4f6bed), .hex(0x0f9d8a), .hex(0xe08a00), .hex(0xd6337f), .hex(0x8250df), .hex(0x1a7f37), .hex(0xcf222e), .hex(0x0969da) },
    };

    pub fn seriesColor(t: *const Theme, i: usize) Rgb {
        return t.series[i % t.series.len];
    }

    /// The accent of a semantic name (`success`, `danger`, ...), if it is one.
    pub fn token(t: *const Theme, name: []const u8) ?Rgb {
        const map = .{
            .{ "primary", "primary" },     .{ "accent", "primary" },  .{ "ink", "ink" },           .{ "text", "ink" },
            .{ "secondary", "secondary" }, .{ "muted", "muted" },     .{ "neutral", "secondary" }, .{ "success", "success" },
            .{ "green", "success" },       .{ "warning", "warning" }, .{ "yellow", "warning" },    .{ "danger", "danger" },
            .{ "red", "danger" },          .{ "error", "danger" },    .{ "info", "info" },         .{ "blue", "info" },
            .{ "purple", "purple" },       .{ "pink", "pink" },       .{ "border", "border" },     .{ "surface", "surface" },
        };
        inline for (map) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry[0])) return @field(t, entry[1]);
        }
        return null;
    }

    /// A `Color` prop: a theme token, a CSS name, hex, `rgb()`, or `hsl()`.
    pub fn parse(t: *const Theme, text: []const u8) ?Rgb {
        const s = std.mem.trim(u8, text, " \t");
        if (t.token(s)) |c| return c;
        return parseCss(s);
    }
};

const css_names = .{
    .{ "black", 0x000000 },       .{ "white", 0xffffff },      .{ "gray", 0x808080 },      .{ "grey", 0x808080 },
    .{ "silver", 0xc0c0c0 },      .{ "orange", 0xffa500 },     .{ "gold", 0xffd700 },      .{ "teal", 0x008080 },
    .{ "cyan", 0x00ffff },        .{ "magenta", 0xff00ff },    .{ "lime", 0x00ff00 },      .{ "navy", 0x000080 },
    .{ "maroon", 0x800000 },      .{ "olive", 0x808000 },      .{ "indigo", 0x4b0082 },    .{ "violet", 0xee82ee },
    .{ "brown", 0xa52a2a },       .{ "coral", 0xff7f50 },      .{ "salmon", 0xfa8072 },    .{ "tomato", 0xff6347 },
    .{ "crimson", 0xdc143c },     .{ "skyblue", 0x87ceeb },    .{ "turquoise", 0x40e0d0 }, .{ "lavender", 0xe6e6fa },
    .{ "beige", 0xf5f5dc },       .{ "tan", 0xd2b48c },        .{ "khaki", 0xf0e68c },     .{ "plum", 0xdda0dd },
    .{ "orchid", 0xda70d6 },      .{ "aqua", 0x00ffff },       .{ "fuchsia", 0xff00ff },   .{ "slategray", 0x708090 },
    .{ "steelblue", 0x4682b4 },   .{ "royalblue", 0x4169e1 },  .{ "seagreen", 0x2e8b57 },  .{ "forestgreen", 0x228b22 },
    .{ "chocolate", 0xd2691e },   .{ "sienna", 0xa0522d },     .{ "darkgreen", 0x006400 }, .{ "darkblue", 0x00008b },
    .{ "darkred", 0x8b0000 },     .{ "lightgray", 0xd3d3d3 },  .{ "darkgray", 0xa9a9a9 },  .{ "hotpink", 0xff69b4 },
    .{ "deepskyblue", 0x00bfff }, .{ "dodgerblue", 0x1e90ff }, .{ "goldenrod", 0xdaa520 }, .{ "mintcream", 0xf5fffa },
};

fn parseHexDigits(h: []const u8) ?Rgb {
    const nibble = struct {
        fn f(c: u8) ?u8 {
            return std.fmt.charToDigit(c, 16) catch null;
        }
    }.f;
    switch (h.len) {
        3, 4 => return .{
            .r = (nibble(h[0]) orelse return null) * 17,
            .g = (nibble(h[1]) orelse return null) * 17,
            .b = (nibble(h[2]) orelse return null) * 17,
        },
        6, 8 => return .hex(std.fmt.parseInt(u24, h[0..6], 16) catch return null),
        else => return null,
    }
}

/// Reads up to four numeric arguments of a CSS color function: `rgb(1 2 3 / 50%)`,
/// `rgb(1, 2, 3)`, `hsl(210deg 50% 40%)`.
fn functionArgs(body: []const u8, out: *[4]f64) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, body, " ,/");
    while (it.next()) |tok| {
        if (n == out.len) break;
        var t = tok;
        var scale: f64 = 1;
        if (std.mem.endsWith(u8, t, "%")) {
            t = t[0 .. t.len - 1];
            scale = 0.01;
        } else if (std.mem.endsWith(u8, t, "deg")) t = t[0 .. t.len - 3];
        out[n] = (std.fmt.parseFloat(f64, t) catch return n) * scale;
        n += 1;
    }
    return n;
}

fn hslToRgb(h_deg: f64, s: f64, l: f64) Rgb {
    const h = @mod(h_deg, 360) / 360;
    const q = if (l < 0.5) l * (1 + s) else l + s - l * s;
    const p = 2 * l - q;
    const hue = struct {
        fn f(pp: f64, qq: f64, tt: f64) f64 {
            var t = tt;
            if (t < 0) t += 1;
            if (t > 1) t -= 1;
            if (t < 1.0 / 6.0) return pp + (qq - pp) * 6 * t;
            if (t < 0.5) return qq;
            if (t < 2.0 / 3.0) return pp + (qq - pp) * (2.0 / 3.0 - t) * 6;
            return pp;
        }
    }.f;
    const to8 = struct {
        fn f(x: f64) u8 {
            return @intFromFloat(std.math.clamp(@round(x * 255), 0, 255));
        }
    }.f;
    return .{ .r = to8(hue(p, q, h + 1.0 / 3.0)), .g = to8(hue(p, q, h)), .b = to8(hue(p, q, h - 1.0 / 3.0)) };
}

/// Parses hex, `rgb()`/`rgba()`, `hsl()`/`hsla()`, and common CSS names.
pub fn parseCss(s: []const u8) ?Rgb {
    if (s.len == 0) return null;
    if (s[0] == '#') return parseHexDigits(s[1..]);
    inline for (css_names) |entry| {
        if (std.ascii.eqlIgnoreCase(s, entry[0])) return .hex(entry[1]);
    }
    const open = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    if (s[s.len - 1] != ')') return null;
    const name = s[0..open];
    var args: [4]f64 = undefined;
    const n = functionArgs(s[open + 1 .. s.len - 1], &args);
    if (n < 3) return null;
    if (std.ascii.eqlIgnoreCase(name, "rgb") or std.ascii.eqlIgnoreCase(name, "rgba")) {
        // Percent channels arrive scaled to 0..1.
        var rgb: [3]u8 = undefined;
        for (0..3) |i| {
            const v = if (args[i] <= 1 and std.mem.indexOfScalar(u8, s, '%') != null) args[i] * 255 else args[i];
            rgb[i] = @intFromFloat(std.math.clamp(@round(v), 0, 255));
        }
        return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
    }
    if (std.ascii.eqlIgnoreCase(name, "hsl") or std.ascii.eqlIgnoreCase(name, "hsla")) {
        return hslToRgb(args[0], std.math.clamp(args[1], 0, 1), std.math.clamp(args[2], 0, 1));
    }
    return null;
}

test "CSS colors" {
    const t = &Theme.dark;
    try std.testing.expect(t.parse("success").?.eql(t.success));
    try std.testing.expect(t.parse("#fff").?.eql(.hex(0xffffff)));
    try std.testing.expect(t.parse("#0ea5e9").?.eql(.hex(0x0ea5e9)));
    try std.testing.expect(t.parse("rgb(255, 0, 128)").?.eql(.{ .r = 255, .g = 0, .b = 128 }));
    try std.testing.expect(t.parse("hsl(0 100% 50%)").?.eql(.hex(0xff0000)));
    try std.testing.expect(t.parse("Teal").?.eql(.hex(0x008080)));
    try std.testing.expect(t.parse("nonsense") == null);
}
