//! Locale collation for `@Sort` (language.md, section 3.4).
//!
//! The spec sorts strings with ECMAScript `localeCompare` and no arguments, which is the
//! root collation of the Unicode Collation Algorithm. Zig has no ICU, so this implements
//! its three levels for the text models write:
//!
//! 1. primary: the base character (spaces and punctuation < digits < letters); accents
//!    and case are ignored, so `é` sorts with `e` and `B` with `b`;
//! 2. secondary: accents (unaccented first);
//! 3. tertiary: case (lowercase first).
//!
//! Latin letters with diacritics (U+00C0 to U+024F) decompose to their base letter, and
//! the common ligatures expand (`æ` as `ae`, `ß` as `ss`). Other scripts sort by code
//! point after Latin. Ties fall back to code point order, so the order is total.

const std = @import("std");
const ecma = @import("ecma.zig");

const Decomposed = struct { cp: u21, base: u8, upper: bool, accent: u21 };

/// Generated from Unicode NFD decompositions.
const latin = [_]Decomposed{
    .{ .cp = 0x00C0, .base = 'a', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x00C1, .base = 'a', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00C2, .base = 'a', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x00C3, .base = 'a', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x00C4, .base = 'a', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x00C5, .base = 'a', .upper = true, .accent = 0x030A },
    .{ .cp = 0x00C7, .base = 'c', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x00C8, .base = 'e', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x00C9, .base = 'e', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00CA, .base = 'e', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x00CB, .base = 'e', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x00CC, .base = 'i', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x00CD, .base = 'i', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00CE, .base = 'i', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x00CF, .base = 'i', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x00D1, .base = 'n', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x00D2, .base = 'o', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x00D3, .base = 'o', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00D4, .base = 'o', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x00D5, .base = 'o', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x00D6, .base = 'o', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x00D9, .base = 'u', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x00DA, .base = 'u', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00DB, .base = 'u', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x00DC, .base = 'u', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x00DD, .base = 'y', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x00E0, .base = 'a', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x00E1, .base = 'a', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00E2, .base = 'a', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x00E3, .base = 'a', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x00E4, .base = 'a', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x00E5, .base = 'a', .upper = false, .accent = 0x030A },
    .{ .cp = 0x00E7, .base = 'c', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x00E8, .base = 'e', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x00E9, .base = 'e', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00EA, .base = 'e', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x00EB, .base = 'e', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x00EC, .base = 'i', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x00ED, .base = 'i', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00EE, .base = 'i', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x00EF, .base = 'i', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x00F1, .base = 'n', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x00F2, .base = 'o', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x00F3, .base = 'o', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00F4, .base = 'o', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x00F5, .base = 'o', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x00F6, .base = 'o', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x00F9, .base = 'u', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x00FA, .base = 'u', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00FB, .base = 'u', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x00FC, .base = 'u', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x00FD, .base = 'y', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x00FF, .base = 'y', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x0100, .base = 'a', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x0101, .base = 'a', .upper = false, .accent = 0x0304 },
    .{ .cp = 0x0102, .base = 'a', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x0103, .base = 'a', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x0104, .base = 'a', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x0105, .base = 'a', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x0106, .base = 'c', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x0107, .base = 'c', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x0108, .base = 'c', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x0109, .base = 'c', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x010A, .base = 'c', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x010B, .base = 'c', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x010C, .base = 'c', .upper = true, .accent = 0x030C },
    .{ .cp = 0x010D, .base = 'c', .upper = false, .accent = 0x030C },
    .{ .cp = 0x010E, .base = 'd', .upper = true, .accent = 0x030C },
    .{ .cp = 0x010F, .base = 'd', .upper = false, .accent = 0x030C },
    .{ .cp = 0x0112, .base = 'e', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x0113, .base = 'e', .upper = false, .accent = 0x0304 },
    .{ .cp = 0x0114, .base = 'e', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x0115, .base = 'e', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x0116, .base = 'e', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x0117, .base = 'e', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x0118, .base = 'e', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x0119, .base = 'e', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x011A, .base = 'e', .upper = true, .accent = 0x030C },
    .{ .cp = 0x011B, .base = 'e', .upper = false, .accent = 0x030C },
    .{ .cp = 0x011C, .base = 'g', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x011D, .base = 'g', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x011E, .base = 'g', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x011F, .base = 'g', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x0120, .base = 'g', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x0121, .base = 'g', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x0122, .base = 'g', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0123, .base = 'g', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0124, .base = 'h', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x0125, .base = 'h', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x0128, .base = 'i', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x0129, .base = 'i', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x012A, .base = 'i', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x012B, .base = 'i', .upper = false, .accent = 0x0304 },
    .{ .cp = 0x012C, .base = 'i', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x012D, .base = 'i', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x012E, .base = 'i', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x012F, .base = 'i', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x0130, .base = 'i', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x0134, .base = 'j', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x0135, .base = 'j', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x0136, .base = 'k', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0137, .base = 'k', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0139, .base = 'l', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x013A, .base = 'l', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x013B, .base = 'l', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x013C, .base = 'l', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x013D, .base = 'l', .upper = true, .accent = 0x030C },
    .{ .cp = 0x013E, .base = 'l', .upper = false, .accent = 0x030C },
    .{ .cp = 0x0143, .base = 'n', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x0144, .base = 'n', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x0145, .base = 'n', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0146, .base = 'n', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0147, .base = 'n', .upper = true, .accent = 0x030C },
    .{ .cp = 0x0148, .base = 'n', .upper = false, .accent = 0x030C },
    .{ .cp = 0x014C, .base = 'o', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x014D, .base = 'o', .upper = false, .accent = 0x0304 },
    .{ .cp = 0x014E, .base = 'o', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x014F, .base = 'o', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x0150, .base = 'o', .upper = true, .accent = 0x030B },
    .{ .cp = 0x0151, .base = 'o', .upper = false, .accent = 0x030B },
    .{ .cp = 0x0154, .base = 'r', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x0155, .base = 'r', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x0156, .base = 'r', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0157, .base = 'r', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0158, .base = 'r', .upper = true, .accent = 0x030C },
    .{ .cp = 0x0159, .base = 'r', .upper = false, .accent = 0x030C },
    .{ .cp = 0x015A, .base = 's', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x015B, .base = 's', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x015C, .base = 's', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x015D, .base = 's', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x015E, .base = 's', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x015F, .base = 's', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0160, .base = 's', .upper = true, .accent = 0x030C },
    .{ .cp = 0x0161, .base = 's', .upper = false, .accent = 0x030C },
    .{ .cp = 0x0162, .base = 't', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0163, .base = 't', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x0164, .base = 't', .upper = true, .accent = 0x030C },
    .{ .cp = 0x0165, .base = 't', .upper = false, .accent = 0x030C },
    .{ .cp = 0x0168, .base = 'u', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x0169, .base = 'u', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x016A, .base = 'u', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x016B, .base = 'u', .upper = false, .accent = 0x0304 },
    .{ .cp = 0x016C, .base = 'u', .upper = true, .accent = 0x0306 },
    .{ .cp = 0x016D, .base = 'u', .upper = false, .accent = 0x0306 },
    .{ .cp = 0x016E, .base = 'u', .upper = true, .accent = 0x030A },
    .{ .cp = 0x016F, .base = 'u', .upper = false, .accent = 0x030A },
    .{ .cp = 0x0170, .base = 'u', .upper = true, .accent = 0x030B },
    .{ .cp = 0x0171, .base = 'u', .upper = false, .accent = 0x030B },
    .{ .cp = 0x0172, .base = 'u', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x0173, .base = 'u', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x0174, .base = 'w', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x0175, .base = 'w', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x0176, .base = 'y', .upper = true, .accent = 0x0302 },
    .{ .cp = 0x0177, .base = 'y', .upper = false, .accent = 0x0302 },
    .{ .cp = 0x0178, .base = 'y', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x0179, .base = 'z', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x017A, .base = 'z', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x017B, .base = 'z', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x017C, .base = 'z', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x017D, .base = 'z', .upper = true, .accent = 0x030C },
    .{ .cp = 0x017E, .base = 'z', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01A0, .base = 'o', .upper = true, .accent = 0x031B },
    .{ .cp = 0x01A1, .base = 'o', .upper = false, .accent = 0x031B },
    .{ .cp = 0x01AF, .base = 'u', .upper = true, .accent = 0x031B },
    .{ .cp = 0x01B0, .base = 'u', .upper = false, .accent = 0x031B },
    .{ .cp = 0x01CD, .base = 'a', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01CE, .base = 'a', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01CF, .base = 'i', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01D0, .base = 'i', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01D1, .base = 'o', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01D2, .base = 'o', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01D3, .base = 'u', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01D4, .base = 'u', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01D5, .base = 'u', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x01D6, .base = 'u', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x01D7, .base = 'u', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x01D8, .base = 'u', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x01D9, .base = 'u', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x01DA, .base = 'u', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x01DB, .base = 'u', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x01DC, .base = 'u', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x01DE, .base = 'a', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x01DF, .base = 'a', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x01E0, .base = 'a', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x01E1, .base = 'a', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x01E6, .base = 'g', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01E7, .base = 'g', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01E8, .base = 'k', .upper = true, .accent = 0x030C },
    .{ .cp = 0x01E9, .base = 'k', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01EA, .base = 'o', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x01EB, .base = 'o', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x01EC, .base = 'o', .upper = true, .accent = 0x0328 },
    .{ .cp = 0x01ED, .base = 'o', .upper = false, .accent = 0x0328 },
    .{ .cp = 0x01F0, .base = 'j', .upper = false, .accent = 0x030C },
    .{ .cp = 0x01F4, .base = 'g', .upper = true, .accent = 0x0301 },
    .{ .cp = 0x01F5, .base = 'g', .upper = false, .accent = 0x0301 },
    .{ .cp = 0x01F8, .base = 'n', .upper = true, .accent = 0x0300 },
    .{ .cp = 0x01F9, .base = 'n', .upper = false, .accent = 0x0300 },
    .{ .cp = 0x01FA, .base = 'a', .upper = true, .accent = 0x030A },
    .{ .cp = 0x01FB, .base = 'a', .upper = false, .accent = 0x030A },
    .{ .cp = 0x0200, .base = 'a', .upper = true, .accent = 0x030F },
    .{ .cp = 0x0201, .base = 'a', .upper = false, .accent = 0x030F },
    .{ .cp = 0x0202, .base = 'a', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x0203, .base = 'a', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x0204, .base = 'e', .upper = true, .accent = 0x030F },
    .{ .cp = 0x0205, .base = 'e', .upper = false, .accent = 0x030F },
    .{ .cp = 0x0206, .base = 'e', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x0207, .base = 'e', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x0208, .base = 'i', .upper = true, .accent = 0x030F },
    .{ .cp = 0x0209, .base = 'i', .upper = false, .accent = 0x030F },
    .{ .cp = 0x020A, .base = 'i', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x020B, .base = 'i', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x020C, .base = 'o', .upper = true, .accent = 0x030F },
    .{ .cp = 0x020D, .base = 'o', .upper = false, .accent = 0x030F },
    .{ .cp = 0x020E, .base = 'o', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x020F, .base = 'o', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x0210, .base = 'r', .upper = true, .accent = 0x030F },
    .{ .cp = 0x0211, .base = 'r', .upper = false, .accent = 0x030F },
    .{ .cp = 0x0212, .base = 'r', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x0213, .base = 'r', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x0214, .base = 'u', .upper = true, .accent = 0x030F },
    .{ .cp = 0x0215, .base = 'u', .upper = false, .accent = 0x030F },
    .{ .cp = 0x0216, .base = 'u', .upper = true, .accent = 0x0311 },
    .{ .cp = 0x0217, .base = 'u', .upper = false, .accent = 0x0311 },
    .{ .cp = 0x0218, .base = 's', .upper = true, .accent = 0x0326 },
    .{ .cp = 0x0219, .base = 's', .upper = false, .accent = 0x0326 },
    .{ .cp = 0x021A, .base = 't', .upper = true, .accent = 0x0326 },
    .{ .cp = 0x021B, .base = 't', .upper = false, .accent = 0x0326 },
    .{ .cp = 0x021E, .base = 'h', .upper = true, .accent = 0x030C },
    .{ .cp = 0x021F, .base = 'h', .upper = false, .accent = 0x030C },
    .{ .cp = 0x0226, .base = 'a', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x0227, .base = 'a', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x0228, .base = 'e', .upper = true, .accent = 0x0327 },
    .{ .cp = 0x0229, .base = 'e', .upper = false, .accent = 0x0327 },
    .{ .cp = 0x022A, .base = 'o', .upper = true, .accent = 0x0308 },
    .{ .cp = 0x022B, .base = 'o', .upper = false, .accent = 0x0308 },
    .{ .cp = 0x022C, .base = 'o', .upper = true, .accent = 0x0303 },
    .{ .cp = 0x022D, .base = 'o', .upper = false, .accent = 0x0303 },
    .{ .cp = 0x022E, .base = 'o', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x022F, .base = 'o', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x0230, .base = 'o', .upper = true, .accent = 0x0307 },
    .{ .cp = 0x0231, .base = 'o', .upper = false, .accent = 0x0307 },
    .{ .cp = 0x0232, .base = 'y', .upper = true, .accent = 0x0304 },
    .{ .cp = 0x0233, .base = 'y', .upper = false, .accent = 0x0304 },
};

const Weights = struct {
    primary: u32,
    secondary: u16 = 0,
    tertiary: u8 = 0,
};

/// Secondary weight of a combining accent, in DUCET order for the common ones.
fn accentWeight(accent: u21) u16 {
    const order = [_]u21{ 0x0301, 0x0300, 0x0306, 0x0302, 0x030C, 0x030A, 0x0308, 0x030B, 0x0303, 0x0307, 0x0327, 0x0328, 0x0304 };
    for (order, 0..) |a, i| if (a == accent) return @intCast(i + 1);
    return @intCast(0x100 + (accent & 0xFF));
}

const class_variable: u32 = 0x0000_0000;
const class_digit: u32 = 0x1000_0000;
const class_latin: u32 = 0x2000_0000;
const class_other: u32 = 0x3000_0000;

fn lookupLatin(cp: u21) ?Decomposed {
    var lo: usize = 0;
    var hi: usize = latin.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (latin[mid].cp == cp) return latin[mid];
        if (latin[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Appends the collation elements of one code point.
fn elements(cp: u21, out: *[3]Weights) []const Weights {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if (std.ascii.isLower(c)) {
            out[0] = .{ .primary = class_latin + c - 'a' };
        } else if (std.ascii.isUpper(c)) {
            out[0] = .{ .primary = class_latin + c - 'A', .tertiary = 1 };
        } else if (std.ascii.isDigit(c)) {
            out[0] = .{ .primary = class_digit + c - '0' };
        } else {
            out[0] = .{ .primary = class_variable + cp };
        }
        return out[0..1];
    }
    const lig: ?[]const u8 = switch (cp) {
        0xDF => "ss",
        0xE6 => "ae",
        0xC6 => "AE",
        0x153 => "oe",
        0x152 => "OE",
        else => null,
    };
    if (lig) |l| {
        for (l, 0..) |c, i| {
            const lower = std.ascii.toLower(c);
            out[i] = .{ .primary = class_latin + lower - 'a', .secondary = 0x200, .tertiary = @intFromBool(std.ascii.isUpper(c)) };
        }
        return out[0..l.len];
    }
    if (lookupLatin(cp)) |d| {
        out[0] = .{ .primary = class_latin + d.base - 'a', .secondary = accentWeight(d.accent), .tertiary = @intFromBool(d.upper) };
        return out[0..1];
    }
    if (ecma.isJsWhitespace(cp) or (cp >= 0x2000 and cp <= 0x2BFF)) {
        out[0] = .{ .primary = class_variable + cp };
        return out[0..1];
    }
    out[0] = .{ .primary = class_other + cp };
    return out[0..1];
}

const Level = enum { primary, secondary, tertiary };

fn weightAt(w: Weights, level: Level) u32 {
    return switch (level) {
        .primary => w.primary,
        .secondary => w.secondary,
        .tertiary => w.tertiary,
    };
}

/// Iterates collation elements of a UTF-8 string.
const Iter = struct {
    s: []const u8,
    i: usize = 0,
    buf: [3]Weights = undefined,
    pending: []const Weights = &.{},

    fn next(it: *Iter) ?Weights {
        while (it.pending.len == 0) {
            if (it.i >= it.s.len) return null;
            const d = ecma.decodeAt(it.s, it.i);
            it.i += d.len;
            it.pending = elements(d.cp, &it.buf);
        }
        const w = it.pending[0];
        it.pending = it.pending[1..];
        return w;
    }
};

fn compareLevel(a: []const u8, b: []const u8, level: Level) std.math.Order {
    var ia: Iter = .{ .s = a };
    var ib: Iter = .{ .s = b };
    while (true) {
        const wa = ia.next();
        const wb = ib.next();
        if (wa == null and wb == null) return .eq;
        if (wa == null) return .lt;
        if (wb == null) return .gt;
        const order = std.math.order(weightAt(wa.?, level), weightAt(wb.?, level));
        if (order != .eq) return order;
    }
}

/// Compares two strings as `a.localeCompare(b)` does under the root locale.
pub fn compare(a: []const u8, b: []const u8) std.math.Order {
    inline for (.{ Level.primary, Level.secondary, Level.tertiary }) |level| {
        const order = compareLevel(a, b, level);
        if (order != .eq) return order;
    }
    return std.mem.order(u8, a, b);
}

test "root collation order" {
    const t = std.testing;
    try t.expectEqual(std.math.Order.lt, compare("a", "b"));
    try t.expectEqual(std.math.Order.lt, compare("b", "B"));
    try t.expectEqual(std.math.Order.lt, compare("B", "é"));
    try t.expectEqual(std.math.Order.lt, compare("é", "Z"));
    try t.expectEqual(std.math.Order.lt, compare("e", "é"));
    try t.expectEqual(std.math.Order.lt, compare("", "a"));
    try t.expectEqual(std.math.Order.lt, compare("10", "9")); // strings, not numbers
    try t.expectEqual(std.math.Order.lt, compare("a b", "ab"));
    try t.expectEqual(std.math.Order.lt, compare("strasse", "straße"));
    try t.expectEqual(std.math.Order.lt, compare("Ångström", "apple"));
    try t.expectEqual(std.math.Order.lt, compare("Ångström", "b"));
    try t.expectEqual(std.math.Order.gt, compare("Zebra", "Ångström"));
    try t.expectEqual(std.math.Order.eq, compare("x", "x"));
}
