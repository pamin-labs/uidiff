//! The YIQ color distance between two pixels and the channel measures
//! the change rules compare.
// YIQ and anti-aliasing logic adapted from Pixelmatch.
// ISC License
//
// Copyright (c) 2025, Mapbox
//
// Permission to use, copy, modify, and/or distribute this software for any purpose
// with or without fee is hereby granted, provided that the above copyright notice
// and this permission notice appear in all copies.
//
// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
// REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND
// FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
// INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS
// OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER
// TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF
// THIS SOFTWARE.

const std = @import("std");
const value = @import("../../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;

const threshold = 0.01;
/// The squared YIQ distance past which two pixels differ.
pub const max_delta = 35215 * threshold * threshold;
/// The largest channel delta still read as speck noise.
pub const faint_speck_delta = 4;

/// Reports whether two pixels differ beyond the color threshold.
pub fn aboveThreshold(a: Pixel, b: Pixel, byte_offset: usize) bool {
    if (value.samePixel(a, b)) return false;
    return aboveColorThreshold(a, b, byte_offset);
}

/// Returns the Pixelmatch checkerboard index of the pixel at (x, y): its RGBA
/// byte offset in `image`, which picks the backdrop of a translucent sample.
pub fn checkerboardIndex(image: Image, x: usize, y: usize) usize {
    return (y * image.width + x) * @sizeOf(Pixel);
}

/// Returns the largest absolute difference across the color channels.
pub fn channelDelta(a: Pixel, b: Pixel) i32 {
    var delta_max: i32 = 0;
    inline for (0..3) |c| delta_max = @max(delta_max, @as(i32, @intCast(@abs(@as(i32, a[c]) - b[c]))));
    return delta_max;
}

/// Returns the sum of the color channels.
pub fn brightness(p: Pixel) i32 {
    return @as(i32, p[0]) + p[1] + p[2];
}

/// Returns the per-channel difference, blending translucent samples over the
/// checkerboard at byte offset `index`.
pub fn delta(a: Pixel, b: Pixel, index: usize) [3]f64 {
    // RGBA8 channel products fit i32 and the validated crop byte index fits i64.
    var d: [3]f64 = undefined;
    if (value.bothOpaque(a, b)) {
        inline for (0..3) |i| d[i] = @floatFromInt(@as(i32, a[i]) - b[i]);
    } else {
        // Pixelmatch blends transparent samples over this checkerboard.
        // The crop byte offset is bounded by the RGBA8 pixel cap and fits both conversions.
        const k: f64 = @floatFromInt(index);
        const green: i64 = @intFromFloat(k / 1.618033988749895);
        const blue: i64 = @intFromFloat(k / 2.618033988749895);
        const back = [3]i32{ 48, 48 + 159 * @as(i32, @intCast(green & 1)), 48 + 159 * @as(i32, @intCast(blue & 1)) };
        const da = @as(i32, a[3]) - b[3];
        inline for (0..3) |i| {
            const diff = @as(i32, a[i]) * a[3] - @as(i32, b[i]) * b[3] - back[i] * da;
            d[i] = @as(f64, @floatFromInt(diff)) / 255;
        }
    }
    return d;
}

/// Returns `k` as a scalar or a splatted vector of `T`.
pub fn constant(comptime T: type, comptime k: f64) T {
    // The opaque-vector threshold is checked exhaustively against f64.
    return switch (@typeInfo(T)) {
        .vector => |v| @splat(@as(v.child, @floatCast(k))),
        .float => @floatCast(k),
        else => @compileError("YIQ requires a scalar or vector floating-point type"),
    };
}

/// Returns the Y (luminance) component of a channel difference.
pub fn luminance(comptime T: type, r: T, g: T, b: T) T {
    return r * constant(T, 0.29889531) + g * constant(T, 0.58662247) + b * constant(T, 0.11448223);
}

/// Returns the weighted squared YIQ distance of a channel difference.
pub fn yiq(comptime T: type, r: T, g: T, b: T) T {
    const y = luminance(T, r, g, b);
    const i = r * constant(T, 0.59597799) - g * constant(T, 0.27417610) - b * constant(T, 0.32180189);
    const q = r * constant(T, 0.21147017) - g * constant(T, 0.52261711) + b * constant(T, 0.31114694);
    return constant(T, 0.5053) * y * y + constant(T, 0.299) * i * i + constant(T, 0.1957) * q * q;
}

// Out of line because inlining measured larger on every target but aarch64
// macOS with Zig 0.17.1; see PR #105.
noinline fn aboveColorThreshold(a: Pixel, b: Pixel, byte_offset: usize) bool {
    const d = delta(a, b, byte_offset);
    return yiq(f64, d[0], d[1], d[2]) > max_delta;
}

test "opaque RGB delta cube has identical f32 and f64 thresholds" {
    const largest: i32 = std.math.maxInt(u8);
    const count = 2 * largest + 1;
    const test_lanes = 8;
    const Deltas = @Vector(test_lanes, i32);
    const Single = @Vector(test_lanes, f32);
    const Double = @Vector(test_lanes, f64);
    for (0..count) |red| {
        const r: Deltas = @splat(@as(i32, @intCast(red)) - largest);
        for (0..count) |green| {
            const g: Deltas = @splat(@as(i32, @intCast(green)) - largest);
            var start: i32 = -largest;
            while (start <= largest) : (start += test_lanes) {
                const b = @min(@as(Deltas, @splat(start)) + std.simd.iota(i32, test_lanes), @as(Deltas, @splat(largest)));
                const single = yiq(Single, @floatFromInt(r), @floatFromInt(g), @floatFromInt(b)) > constant(Single, max_delta);
                const double = yiq(Double, @floatFromInt(r), @floatFromInt(g), @floatFromInt(b)) > constant(Double, max_delta);
                if (!@reduce(.And, single == double)) return error.TestUnexpectedResult;
            }
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
