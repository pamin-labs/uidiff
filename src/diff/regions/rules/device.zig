//! Device-pixel indexes, whole-pixel boxes, the viewport and the end of an
//! extent a scan reads from, shared by region rules.

const std = @import("std");
const value = @import("../../../value.zig");

/// Which end of an extent along an axis a scan reads from: its first index
/// or its last.
pub const ExtentEnd = enum { first, last };

/// Converts a validated device coordinate to a pixel index. Out of line
/// because one shared copy measured no larger than inlining on any release
/// target and smaller on Linux and Windows; see PR #116.
pub noinline fn index(coordinate: f64) usize {
    return @intFromFloat(coordinate);
}

/// Converts a validated box to whole pixels, as `Box.wholePixels` does. Out
/// of line because one shared copy measured smaller than inlining on x86_64
/// Linux and Windows and no larger on macOS and aarch64 Windows; see PR #120.
pub noinline fn wholePixels(box: value.Box) value.PixelRect {
    return box.wholePixels();
}

/// Reports whether both images have one size.
pub fn sameSize(pair: value.Pair) bool {
    return std.meta.eql(pair.before.size(), pair.after.size());
}

/// Gives the whole image as a box when both images have one size.
pub fn viewport(pair: value.Pair) ?value.Box {
    if (!sameSize(pair)) return null;
    return .fromPixels(0, 0, pair.before.width, pair.before.height);
}

test {
    std.testing.refAllDecls(@This());
}
