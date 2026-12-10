//! ECMAScript value semantics that OpenUI Lang inherits.
//!
//! The spec (language.md, section 3.1) requires clients in other languages to reproduce
//! ECMA-262 `ToNumber` for strings, `Number::toString`, `parseFloat`, and the whitespace
//! set used by `String.prototype.trim`. Everything here is allocation-free and works on
//! UTF-8 byte slices.

const std = @import("std");

/// The JavaScript `WhiteSpace` and `LineTerminator` code points (ECMA-262, 12.2 and 12.3).
pub fn isJsWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        0x2000...0x200A => true,
        else => false,
    };
}

/// Decodes the code point at `s[i..]`, returning it and its byte length. Invalid UTF-8
/// reads as a single opaque byte so scanning never fails.
pub fn decodeAt(s: []const u8, i: usize) struct { cp: u21, len: u3 } {
    const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .cp = s[i], .len = 1 };
    if (i + len > s.len) return .{ .cp = s[i], .len = 1 };
    const cp = std.unicode.utf8Decode(s[i..][0..len]) catch return .{ .cp = s[i], .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// Length in bytes of the JavaScript whitespace code point ending at `s[0..end]`, or 0.
fn whitespaceBefore(s: []const u8, end: usize) usize {
    var start = end;
    var n: usize = 0;
    while (start > 0 and n < 4) {
        start -= 1;
        n += 1;
        if (s[start] & 0xC0 != 0x80) break;
    }
    const d = decodeAt(s, start);
    if (start + d.len == end and isJsWhitespace(d.cp)) return d.len;
    return 0;
}

/// `String.prototype.trimStart`.
pub fn trimStart(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        const d = decodeAt(s, i);
        if (!isJsWhitespace(d.cp)) break;
        i += d.len;
    }
    return s[i..];
}

/// `String.prototype.trimEnd`.
pub fn trimEnd(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        const n = whitespaceBefore(s, end);
        if (n == 0) break;
        end -= n;
    }
    return s[0..end];
}

/// `String.prototype.trim`.
pub fn trim(s: []const u8) []const u8 {
    return trimEnd(trimStart(s));
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Length of the longest `StrUnsignedDecimalLiteral` prefix of `s` (digits, an optional
/// fraction and an optional exponent, or `Infinity`), or 0 when there is none.
fn decimalLiteralLen(s: []const u8) usize {
    if (std.mem.startsWith(u8, s, "Infinity")) return "Infinity".len;
    var i: usize = 0;
    var digits: usize = 0;
    while (i < s.len and isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        var j = i + 1;
        var frac: usize = 0;
        while (j < s.len and isDigit(s[j])) : (j += 1) frac += 1;
        if (digits + frac > 0) {
            i = j;
            digits += frac;
        }
    }
    if (digits == 0) return 0;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        const exp_start = j;
        while (j < s.len and isDigit(s[j])) j += 1;
        if (j > exp_start) i = j;
    }
    return i;
}

fn parseDecimal(literal: []const u8) f64 {
    if (std.mem.eql(u8, literal, "Infinity")) return std.math.inf(f64);
    return std.fmt.parseFloat(f64, literal) catch std.math.nan(f64);
}

fn parseRadix(digits: []const u8, radix: u8) f64 {
    if (digits.len == 0) return std.math.nan(f64);
    var result: f64 = 0;
    for (digits) |c| {
        const d = std.fmt.charToDigit(c, radix) catch return std.math.nan(f64);
        result = result * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(d));
    }
    return result;
}

/// ECMA-262 `StringToNumber`: the whole trimmed string must be a numeric literal.
/// Returns NaN when it is not. An empty or all-whitespace string is 0.
pub fn stringToNumber(input: []const u8) f64 {
    const s = trim(input);
    if (s.len == 0) return 0;
    if (s.len > 2 and s[0] == '0') {
        const radix: u8 = switch (s[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (radix != 0) return parseRadix(s[2..], radix);
    }
    var body = s;
    var negative = false;
    if (body[0] == '+' or body[0] == '-') {
        negative = body[0] == '-';
        body = body[1..];
    }
    const len = decimalLiteralLen(body);
    if (len == 0 or len != body.len) return std.math.nan(f64);
    const value = parseDecimal(body);
    return if (negative) -value else value;
}

/// ECMA-262 `parseFloat`: the longest numeric prefix after leading whitespace, or NaN.
pub fn parseFloatPrefix(input: []const u8) f64 {
    const s = trimStart(input);
    var body = s;
    var negative = false;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
        negative = body[0] == '-';
        body = body[1..];
    }
    const len = decimalLiteralLen(body);
    if (len == 0) return std.math.nan(f64);
    const value = parseDecimal(body[0..len]);
    return if (negative) -value else value;
}

/// Writes `Number::toString(x)` with radix 10 (ECMA-262, 6.1.6.1.20).
pub fn formatNumber(writer: *std.Io.Writer, x: f64) std.Io.Writer.Error!void {
    if (std.math.isNan(x)) return writer.writeAll("NaN");
    if (x == 0) return writer.writeAll("0");
    if (std.math.isInf(x)) return writer.writeAll(if (x < 0) "-Infinity" else "Infinity");
    if (x < 0) {
        try writer.writeByte('-');
        return formatNumber(writer, -x);
    }

    // Shortest round-trip digits: render scientific ("d.ddde±x") and split it.
    var buf: [std.fmt.float.min_buffer_size]u8 = undefined;
    const sci = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    var digit_buf: [32]u8 = undefined;
    var k: usize = 0;
    for (sci[0..e_at]) |c| {
        if (c == '.') continue;
        digit_buf[k] = c;
        k += 1;
    }
    while (k > 1 and digit_buf[k - 1] == '0') k -= 1;
    const digits = digit_buf[0..k];
    const exp10 = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    // value = 0.d1d2...dk × 10^n
    const n: i32 = exp10 + 1;
    const ki: i32 = @intCast(k);

    if (ki <= n and n <= 21) {
        try writer.writeAll(digits);
        try writer.splatByteAll('0', @intCast(n - ki));
    } else if (0 < n and n <= 21) {
        const split: usize = @intCast(n);
        try writer.writeAll(digits[0..split]);
        try writer.writeByte('.');
        try writer.writeAll(digits[split..]);
    } else if (-6 < n and n <= 0) {
        try writer.writeAll("0.");
        try writer.splatByteAll('0', @intCast(-n));
        try writer.writeAll(digits);
    } else {
        try writer.writeByte(digits[0]);
        if (k > 1) {
            try writer.writeByte('.');
            try writer.writeAll(digits[1..]);
        }
        try writer.writeByte('e');
        try writer.writeByte(if (n - 1 < 0) '-' else '+');
        try writer.print("{d}", .{@abs(n - 1)});
    }
}

/// `Number::toString` into a caller buffer (32 bytes always suffice).
pub fn numberToString(buf: []u8, x: f64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    formatNumber(&w, x) catch unreachable;
    return w.buffered();
}

/// JavaScript `Math.round`: rounds half up (towards +∞).
pub fn mathRound(x: f64) f64 {
    if (std.math.isNan(x) or std.math.isInf(x)) return x;
    const f = @floor(x);
    return if (x - f >= 0.5) f + 1 else f;
}

/// JavaScript `%` on numbers (the sign follows the dividend), like `@rem` for floats.
pub fn remainder(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b) or std.math.isInf(a) or b == 0) return std.math.nan(f64);
    if (std.math.isInf(b)) return a;
    return @rem(a, b);
}

// ─── Tests ──────────────────────────────────────────────────────────────────

fn expectNumberString(expected: []const u8, x: f64) !void {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, numberToString(&buf, x));
}

test "Number::toString matches ECMAScript" {
    try expectNumberString("0", 0);
    try expectNumberString("0", -0.0);
    try expectNumberString("1", 1);
    try expectNumberString("-3", -3);
    try expectNumberString("0.1", 0.1);
    var tenth: f64 = 0.1;
    _ = &tenth;
    try expectNumberString("0.30000000000000004", tenth + 0.2);
    try expectNumberString("123.456", 123.456);
    try expectNumberString("100", 100);
    try expectNumberString("1e+21", 1e21);
    try expectNumberString("100000000000000000000", 1e20);
    try expectNumberString("0.000001", 0.000001);
    try expectNumberString("1e-7", 1e-7);
    try expectNumberString("1.5e-7", 1.5e-7);
    try expectNumberString("1.7976931348623157e+308", std.math.floatMax(f64));
    try expectNumberString("5e-324", std.math.floatTrueMin(f64));
    try expectNumberString("NaN", std.math.nan(f64));
    try expectNumberString("Infinity", std.math.inf(f64));
    try expectNumberString("-Infinity", -std.math.inf(f64));
}

test "StringToNumber follows ECMA-262" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 5), stringToNumber("5"));
    try t.expectEqual(@as(f64, 5), stringToNumber("  5\n"));
    try t.expectEqual(@as(f64, 0), stringToNumber(""));
    try t.expectEqual(@as(f64, 0), stringToNumber("   "));
    try t.expectEqual(@as(f64, -3), stringToNumber("-3"));
    try t.expectEqual(@as(f64, 0.5), stringToNumber(".5"));
    try t.expectEqual(@as(f64, 5), stringToNumber("5."));
    try t.expectEqual(@as(f64, 1500), stringToNumber("1.5e3"));
    try t.expectEqual(@as(f64, 255), stringToNumber("0xff"));
    try t.expectEqual(@as(f64, 5), stringToNumber("0b101"));
    try t.expect(std.math.isInf(stringToNumber("-Infinity")));
    try t.expect(std.math.isNan(stringToNumber("abc")));
    try t.expect(std.math.isNan(stringToNumber("12abc")));
    try t.expect(std.math.isNan(stringToNumber("1e")));
    try t.expect(std.math.isNan(stringToNumber("-0x10")));
    try t.expect(std.math.isNan(stringToNumber(".")));
}

test "parseFloat reads the longest numeric prefix" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 12), parseFloatPrefix("12abc"));
    try t.expectEqual(@as(f64, -1.5), parseFloatPrefix("  -1.5x"));
    try t.expectEqual(@as(f64, 1), parseFloatPrefix("1e"));
    try t.expect(std.math.isNan(parseFloatPrefix("abc")));
    try t.expect(std.math.isNan(parseFloatPrefix("")));
}

test "trim removes JavaScript whitespace, including Unicode spaces" {
    const t = std.testing;
    try t.expectEqualStrings("a b", trim(" \t\n a b \r\n"));
    try t.expectEqualStrings("x", trim("\u{00A0}\u{FEFF}x\u{3000}"));
    try t.expectEqualStrings("", trim("  "));
    try t.expectEqualStrings("é", trim("é"));
}

test "Math.round rounds halves up" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 3), mathRound(2.5));
    try t.expectEqual(@as(f64, -2), mathRound(-2.5));
    try t.expectEqual(@as(f64, 1), mathRound(0.5));
}
