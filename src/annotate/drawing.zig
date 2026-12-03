//! Row drawing, typography, colors and labels for the sheet.
const std = @import("std");

/// Rasterizes shapes and bitmap text one sheet row at a time.
pub const canvas = @import("drawing/canvas.zig");
/// Labels and format strings of the sheet.
pub const copy = @import("drawing/copy.zig");
/// Colors and labels for the sheet.
pub const palette = @import("drawing/palette.zig");
/// Bitmap glyphs, typographic metrics and formatted sheet labels.
pub const text = @import("drawing/text.zig");

test {
    std.testing.refAllDecls(@This());
}
