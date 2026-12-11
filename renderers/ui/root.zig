//! Renderer-independent UI support for OpenUI: what every surface (desktop, terminal,
//! web) needs besides the drawing itself.
//!
//! - `props`: typed, defensive access to an element's props while it streams;
//! - `color`: the theme, the chart palette, and CSS colors for `Color` props;
//! - `anim`: keyed tweens, so values glide to new targets instead of jumping;
//! - `chart`: the chart data model (series, scales, nice ticks, stacking, slices);
//! - `markdown`: inline spans for **bold**, *italic*, `code`, and [links](url);
//! - `icons`: Lucide icon names to glyphs;
//! - `geometry`: transforms and SVG path data for `Svg`;
//! - `syntax`: a forgiving highlighter for code and OpenUI Lang.

pub const props = @import("props.zig");
pub const color = @import("color.zig");
pub const anim = @import("anim.zig");
pub const chart = @import("chart.zig");
pub const markdown = @import("markdown.zig");
pub const icons = @import("icons.zig");
pub const geometry = @import("geometry.zig");
pub const syntax = @import("syntax.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
