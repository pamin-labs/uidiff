//! Dimensions and decoded pixel bytes shared by the JPEG, PNG and WebP
//! bindings.
const std = @import("std");
const value = @import("../value.zig");

/// A decoder probe that needs only the image dimensions.
pub const Header = struct { size: value.Size };

/// Converts signed decoder dimensions. The registry checks the image limits.
pub fn fromC(width: c_int, height: c_int) value.Image.Invalid!value.Size {
    return .{
        .width = std.math.cast(usize, width) orelse return error.InvalidImage,
        .height = std.math.cast(usize, height) orelse return error.InvalidImage,
    };
}

/// Returns a probed size's pixel count, refusing an empty axis as invalid
/// and any other size without a pixel count as too large.
pub fn pixelCount(size: value.Size) (value.Image.Invalid || error{ImageTooLarge})!usize {
    return size.pixelCount() orelse if (size.width == 0 or size.height == 0) error.InvalidImage else error.ImageTooLarge;
}

/// The bytes of a probed size's RGBA8 pixels. Assumes that the size has a
/// pixel count, which the codec registry checked before any decoder runs.
pub fn pixelBytes(size: value.Size) usize {
    // Not size.pixelCount().?: checking again measured larger on the Linux
    // CLIs; see PR #113.
    return size.width * size.height * @sizeOf(value.Pixel);
}

test "decoder dimensions reject either negative axis" {
    try std.testing.expectError(error.InvalidImage, fromC(-1, 1));
    try std.testing.expectError(error.InvalidImage, fromC(1, -1));
    try std.testing.expectEqual(value.Size{ .width = 30, .height = 40 }, try fromC(30, 40));
}

test {
    std.testing.refAllDecls(@This());
}
