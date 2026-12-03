//! Integer division rounded to the nearest integer.
const std = @import("std");

/// Divides rounding to the nearest integer, a half up. Vectors divide lane by
/// lane. The denominator is positive.
pub fn divRound(numerator: anytype, denominator: @TypeOf(numerator)) @TypeOf(numerator) {
    const T = @TypeOf(numerator);
    const two: T = if (@typeInfo(T) == .vector) @splat(2) else 2;
    return @divFloor(numerator + @divFloor(denominator, two), denominator);
}

test "divRound rounds a half up, lane by lane on vectors" {
    try std.testing.expectEqual(@as(usize, 2), divRound(@as(usize, 7), 4));
    try std.testing.expectEqual(@as(usize, 2), divRound(@as(usize, 6), 4));
    try std.testing.expectEqual(@as(usize, 1), divRound(@as(usize, 5), 4));
    const totals: @Vector(4, u32) = .{ 0, 7, 8, 22 };
    try std.testing.expectEqual(@Vector(4, u32){ 0, 0, 1, 1 }, divRound(totals, @splat(15)));
}

test {
    std.testing.refAllDecls(@This());
}
