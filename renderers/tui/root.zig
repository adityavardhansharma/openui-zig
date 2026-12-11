//! OpenUI in the terminal: a pure-Zig renderer (standard library only, no C) that draws
//! the Intelligent UI library while a response streams.
//!
//! - `term`: raw mode, alternate screen, size, key and mouse decoding;
//! - `screen`: a double-buffered cell grid that writes only what changed;
//! - `canvas`: braille dots for charts and drawings;
//! - `render`: layout and drawing of every component, focus and widget state;
//! - `viewer`: the interactive loop around a `Runtime`.

pub const term = @import("term.zig");
pub const screen = @import("screen.zig");
pub const canvas = @import("canvas.zig");
pub const render = @import("render.zig");
pub const bigfont = @import("bigfont.zig");
pub const svg = @import("svg.zig");
pub const viewer = @import("viewer.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
