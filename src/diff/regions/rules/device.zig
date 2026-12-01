//! Device-pixel indexes and the viewport shared by region rules.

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

inline fn directIndex(coordinate: f64) usize {
    return @intFromFloat(coordinate);
}

noinline fn sharedIndex(coordinate: f64) usize {
    return directIndex(coordinate);
}

test {
    std.testing.refAllDecls(@This());
}
