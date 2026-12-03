//! Device-pixel indexes, the viewport and box overlap shared by region rules.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../../../value.zig");

/// Converts a validated device coordinate to a pixel index.
pub const index = if (builtin.cpu.arch == .x86_64) sharedIndex else directIndex;

/// Reports whether both images have one size.
pub fn sameSize(pair: value.Pair) bool {
    return std.meta.eql(pair.before.size(), pair.after.size());
}

/// Gives the whole image as a box when both images have one size.
pub fn viewport(pair: value.Pair) ?value.Box {
    if (!sameSize(pair)) return null;
    return .fromPixels(0, 0, pair.before.width, pair.before.height);
}

/// Returns how far two boxes overlap along `axis`. A negative result is the
/// gap between them.
pub fn overlapAlong(axis: value.Axis, a: value.Box, b: value.Box) f64 {
    const a_first, const a_end = axis.extent(a);
    const b_first, const b_end = axis.extent(b);
    return @min(a_end, b_end) - @max(a_first, b_first);
}

inline fn directIndex(coordinate: f64) usize {
    return @intFromFloat(coordinate);
}

noinline fn sharedIndex(coordinate: f64) usize {
    return directIndex(coordinate);
}

test "overlap along an axis is negative across a gap" {
    const a = value.Box.fromPixels(0, 0, 10, 4);
    const b = value.Box.fromPixels(6, 7, 10, 4);
    try std.testing.expectEqual(@as(f64, 4), overlapAlong(.column, a, b));
    try std.testing.expectEqual(@as(f64, 4), overlapAlong(.column, b, a));
    try std.testing.expectEqual(@as(f64, -3), overlapAlong(.row, a, b));
    try std.testing.expectEqual(@as(f64, -3), overlapAlong(.row, b, a));
    const inner = value.Box.fromPixels(2, 1, 3, 2);
    try std.testing.expectEqual(@as(f64, 3), overlapAlong(.column, a, inner));
    try std.testing.expectEqual(@as(f64, 2), overlapAlong(.row, a, inner));
}

test {
    std.testing.refAllDecls(@This());
}
