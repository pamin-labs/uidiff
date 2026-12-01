//! Device-pixel indexes shared by region rules.

const std = @import("std");
const builtin = @import("builtin");

/// Converts a validated device coordinate to a pixel index.
pub const index = if (builtin.cpu.arch == .x86_64) sharedIndex else directIndex;

inline fn directIndex(coordinate: f64) usize {
    return @intFromFloat(coordinate);
}

noinline fn sharedIndex(coordinate: f64) usize {
    return directIndex(coordinate);
}

test {
    std.testing.refAllDecls(@This());
}
