//! Row drawing, typography, colors and labels for the sheet.
const std = @import("std");

/// `Line`: fills, rounded rectangles and text clipped to the one sheet row being written.
pub const canvas = @import("drawing/canvas.zig");
/// The sheet's headings, side names and caption format strings, kept out of the drawing code.
pub const copy = @import("drawing/copy.zig");
/// The sheet's RGBA colors, including each mark kind's tint and name.
pub const palette = @import("drawing/palette.zig");
/// The embedded font's faces and metrics, and `Text`, a label formatted without allocating.
pub const text = @import("drawing/text.zig");

test {
    std.testing.refAllDecls(@This());
}
