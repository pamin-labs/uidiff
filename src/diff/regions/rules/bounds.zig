//! Device-pixel bounds shared by region rules.

const std = @import("std");
const builtin = @import("builtin");

/// Selects the horizontal or vertical coordinate order.
pub const RailAxis = enum { horizontal, vertical };

/// Selects the start or end edge along an axis.
pub const RailEnd = enum { start, end };

/// Converts a validated device coordinate to a pixel index.
pub const deviceIndex = if (builtin.cpu.arch == .x86_64) sharedDeviceIndex else directDeviceIndex;

inline fn directDeviceIndex(coordinate: f64) usize {
    return @intFromFloat(coordinate);
}

noinline fn sharedDeviceIndex(coordinate: f64) usize {
    return directDeviceIndex(coordinate);
}

test {
    std.testing.refAllDecls(@This());
}
