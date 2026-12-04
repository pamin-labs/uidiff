//! Models color transmission through a translucent scrim.

const std = @import("std");
const value = @import("../../../value.zig");

/// An affine dimming model for opaque pixels.
pub const Scrim = struct {
    transmission: f32,
    base: @Vector(3, f32),

    /// Measures the largest channel difference from the predicted shade.
    pub fn residual(self: Scrim, before: value.Pixel, after: value.Pixel) f32 {
        return @reduce(.Max, @abs(tone(after) - self.predict(before)));
    }

    /// Reports whether the pixel matches the predicted shade within rounding.
    pub fn matches(self: Scrim, before: value.Pixel, after: value.Pixel) bool {
        return value.bothOpaque(before, after) and self.residual(before, after) <= rounding;
    }

    /// Reports whether a pixel matches additional shadow on the predicted shade.
    pub fn shadow(self: Scrim, before: value.Pixel, after: value.Pixel) bool {
        if (!value.bothOpaque(before, after)) return false;
        const predicted = self.predict(before);
        const actual = tone(after);
        const transmission = shadowTransmission(predicted, actual) orelse return false;
        return @reduce(.Max, @abs(actual - predicted * @as(@Vector(3, f32), @splat(transmission)))) <= rounding;
    }

    fn predict(self: Scrim, before: value.Pixel) @Vector(3, f32) {
        return tone(before) * @as(@Vector(3, f32), @splat(self.transmission)) + self.base;
    }
};

/// Maximum channel deviation accepted by the dimming model.
pub const rounding = 2.0;

/// Lower transmission bound for a shadow over the dimmed background.
const min_shadow_transmission = 0.82;

/// Gives the share of the light of `lit` that `shaded` keeps, when it is one a
/// shadow keeps: at least min_shadow_transmission and less than 1. Null when
/// `lit` sums to zero or less, or the share is outside that window.
pub fn shadowTransmission(lit: @Vector(3, f32), shaded: @Vector(3, f32)) ?f32 {
    const total = @reduce(.Add, lit);
    if (total <= 0) return null;
    const transmission = @reduce(.Add, shaded) / total;
    if (transmission < min_shadow_transmission or transmission >= 1) return null;
    return transmission;
}

/// Returns the sum of absolute channel differences.
pub fn toneDistance(a: value.Pixel, b: value.Pixel) f32 {
    return @reduce(.Add, @abs(tone(a) - tone(b)));
}

/// Converts the RGB channels to a vector for color comparisons.
pub fn tone(p: value.Pixel) @Vector(3, f32) {
    return @floatFromInt(@as(@Vector(3, u8), p[0..3].*));
}

test "a shadow keeps at least the minimum share and less than all of the light" {
    const lit: @Vector(3, f32) = .{ 100, 100, 100 };
    try std.testing.expectEqual(@as(?f32, 0.9), shadowTransmission(lit, .{ 90, 90, 90 }));
    // 246 / 300 rounds to the same f32 as min_shadow_transmission: the inclusive edge.
    try std.testing.expectEqual(@as(?f32, min_shadow_transmission), shadowTransmission(lit, .{ 82, 82, 82 }));
    try std.testing.expectEqual(null, shadowTransmission(lit, .{ 81, 81, 81 }));
    try std.testing.expectEqual(null, shadowTransmission(lit, lit));
    try std.testing.expectEqual(null, shadowTransmission(@splat(0), .{ 0, 0, 0 }));
}

test {
    std.testing.refAllDecls(@This());
}
