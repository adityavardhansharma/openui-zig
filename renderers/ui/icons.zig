//! Lucide icon names (`Icon("map-pin")`, `Badge(..., icon)`, `Button(..., icon)`) as
//! Unicode glyphs, for surfaces that draw text. Common names map to a symbol of similar
//! meaning; an unknown name falls back to a small dot so layout stays stable.

const std = @import("std");

const table = [_]struct { []const u8, []const u8 }{
    .{ "check", "✓" },           .{ "check-circle", "✔" },     .{ "circle-check", "✔" },    .{ "x", "✕" },
    .{ "x-circle", "✖" },        .{ "circle-x", "✖" },         .{ "plus", "+" },            .{ "minus", "−" },
    .{ "star", "★" },            .{ "heart", "♥" },            .{ "info", "ⓘ" },            .{ "alert-triangle", "⚠" },
    .{ "triangle-alert", "⚠" },  .{ "alert-circle", "⚠" },     .{ "circle-alert", "⚠" },    .{ "help-circle", "?" },
    .{ "arrow-right", "→" },     .{ "arrow-left", "←" },       .{ "arrow-up", "↑" },        .{ "arrow-down", "↓" },
    .{ "arrow-up-right", "↗" },  .{ "arrow-down-right", "↘" }, .{ "chevron-right", "›" },   .{ "chevron-left", "‹" },
    .{ "chevron-down", "⌄" },    .{ "chevron-up", "⌃" },       .{ "trending-up", "↗" },     .{ "trending-down", "↘" },
    .{ "clock", "◷" },           .{ "timer", "⏱" },            .{ "calendar", "▦" },        .{ "map-pin", "⌖" },
    .{ "map", "▤" },             .{ "globe", "◍" },            .{ "home", "⌂" },            .{ "house", "⌂" },
    .{ "user", "◉" },            .{ "users", "◉◉" },           .{ "mail", "✉" },            .{ "phone", "✆" },
    .{ "search", "⌕" },          .{ "settings", "⚙" },         .{ "cog", "⚙" },             .{ "zap", "ϟ" },
    .{ "bolt", "ϟ" },            .{ "flame", "♨" },            .{ "sun", "☀" },             .{ "moon", "☾" },
    .{ "cloud", "☁" },           .{ "cloud-rain", "☂" },       .{ "umbrella", "☂" },        .{ "snowflake", "❄" },
    .{ "wind", "≋" },            .{ "droplet", "◆" },          .{ "thermometer", "⊺" },     .{ "music", "♪" },
    .{ "play", "▶" },            .{ "pause", "⏸" },            .{ "stop", "■" },            .{ "refresh-cw", "↻" },
    .{ "rotate-cw", "↻" },       .{ "download", "⤓" },         .{ "upload", "⤒" },          .{ "link", "⛓" },
    .{ "external-link", "↗" },   .{ "copy", "⧉" },             .{ "edit", "✎" },            .{ "pencil", "✎" },
    .{ "trash", "⌫" },           .{ "trash-2", "⌫" },          .{ "lock", "⚿" },            .{ "unlock", "⚿" },
    .{ "eye", "◉" },             .{ "bell", "♫" },             .{ "flag", "⚑" },            .{ "bookmark", "⚐" },
    .{ "tag", "⌗" },             .{ "hash", "#" },             .{ "dollar-sign", "$" },     .{ "euro", "€" },
    .{ "credit-card", "▭" },     .{ "shopping-cart", "⊻" },    .{ "package", "▣" },         .{ "truck", "⛟" },
    .{ "plane", "✈" },           .{ "car", "⛍" },              .{ "train", "⛢" },           .{ "bike", "⚲" },
    .{ "coffee", "☕" },          .{ "utensils", "⑂" },         .{ "book", "▥" },            .{ "book-open", "▥" },
    .{ "file", "▯" },            .{ "file-text", "▤" },        .{ "folder", "▰" },          .{ "image", "▨" },
    .{ "camera", "◘" },          .{ "video", "▶" },            .{ "mic", "◖" },             .{ "headphones", "◠" },
    .{ "code", "⟨⟩" },           .{ "terminal", "❯" },         .{ "cpu", "▦" },             .{ "database", "⛁" },
    .{ "server", "▤" },          .{ "wifi", "◠" },             .{ "battery", "▭" },         .{ "activity", "∿" },
    .{ "bar-chart", "▇" },       .{ "bar-chart-2", "▇" },      .{ "chart-bar", "▇" },       .{ "pie-chart", "◔" },
    .{ "chart-pie", "◔" },       .{ "line-chart", "∿" },       .{ "chart-line", "∿" },      .{ "target", "◎" },
    .{ "award", "✪" },           .{ "trophy", "♛" },           .{ "gift", "⌺" },            .{ "smile", "☺" },
    .{ "frown", "☹" },           .{ "thumbs-up", "✓" },        .{ "thumbs-down", "✗" },     .{ "lightbulb", "◌" },
    .{ "sparkles", "✦" },        .{ "sparkle", "✦" },          .{ "rocket", "➶" },          .{ "leaf", "❧" },
    .{ "tree", "♣" },            .{ "mountain", "▲" },         .{ "waves", "≈" },           .{ "radio", "◉" },
    .{ "shield", "⛨" },          .{ "key", "⚷" },              .{ "list", "≡" },            .{ "menu", "≡" },
    .{ "grid", "▦" },            .{ "layout", "▥" },           .{ "filter", "⊽" },          .{ "sort", "⇅" },
    .{ "more-horizontal", "⋯" }, .{ "more-vertical", "⋮" },    .{ "circle", "○" },          .{ "square", "□" },
    .{ "triangle", "△" },        .{ "dot", "•" },
};

/// A glyph for a Lucide icon name; unknown names give `•`.
pub fn glyph(name: []const u8) []const u8 {
    for (table) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return "•";
}

test "known and unknown icons" {
    try std.testing.expectEqualStrings("✓", glyph("check"));
    try std.testing.expectEqualStrings("•", glyph("no-such-icon"));
}
