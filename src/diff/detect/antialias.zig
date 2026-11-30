//! Pixelmatch's anti-aliasing test: whether a changed pixel sits on an
//! anti-aliased edge in either image.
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
const distance = @import("distance.zig");
const Pixel = value.Pixel;
const Raster = @import("raster.zig").Raster;
const SampledRaster = @import("raster.zig").SampledRaster;
const Neighborhood = @import("raster.zig").Neighborhood;

const Point = struct { x: usize, y: usize };

/// Reports whether the pixel at (x, y) of `a` sits on an anti-aliased edge that
/// `b` repeats. The neighborhood check exits as soon as it rules out anti-aliasing.
pub fn antialiased(a: SampledRaster, b: SampledRaster, x: usize, y: usize) bool {
    const cx = a.left + x;
    const cy = a.top + y;
    const p = a.sample(cx, cy);
    const around: Neighborhood = .init(cx, cy, 1, a.image.size());
    // The last column and row of the neighborhood, inclusive.
    const x2 = around.x.end - 1;
    const y2 = around.y.end - 1;
    // Three matching neighbours already rule out anti-aliasing. Check the
    // centre row first, which is usually flat inside filled components.
    if (around.x.first != cx and x2 != cx and value.samePixel(p, a.sample(around.x.first, cy)) and value.samePixel(p, a.sample(x2, cy)) and
        ((around.y.first != cy and value.samePixel(p, a.sample(cx, around.y.first))) or (y2 != cy and value.samePixel(p, a.sample(cx, y2))))) return false;
    const k = distance.checkerboardIndex(a.image, cx, cy);
    var zeroes: usize = @intFromBool(cx == around.x.first or cx == x2 or cy == around.y.first or cy == y2);
    var min: f64 = 0;
    var max: f64 = 0;
    var dark: Point = undefined;
    var light: Point = undefined;
    for (around.x.first..around.x.end) |nx| {
        for (around.y.first..around.y.end) |ny| {
            if (nx == cx and ny == cy) continue;
            const q = a.sample(nx, ny);
            const d = if (value.samePixel(p, q)) 0 else lumaDelta(p, q, k);
            if (d == 0) {
                zeroes += 1;
                if (zeroes > 2) return false;
            } else if (d < min) {
                min = d;
                dark = .{ .x = nx, .y = ny };
            } else if (d > max) {
                max = d;
                light = .{ .x = nx, .y = ny };
            }
        }
    }
    if (min == 0 or max == 0) return false;
    return hasSiblings(a, b, dark, y) or hasSiblings(a, b, light, y);
}

fn hasSiblings(a: SampledRaster, b: SampledRaster, p: Point, y: usize) bool {
    // The extremum is at most one row from the centre in the first image.
    const row = b.top + y + 1;
    const offset = a.top + y + 1 - p.y;
    if (row < offset or row - offset >= b.image.height or p.x >= b.image.width) return false;
    const mapped_y = row - offset;
    return siblings(a, p) and siblings(b, .{ .x = p.x, .y = mapped_y });
}

fn lumaDelta(a: Pixel, b: Pixel, index: usize) f64 {
    const d = distance.delta(a, b, index);
    return distance.luminance(f64, d[0], d[1], d[2]);
}

fn siblings(a: SampledRaster, p: Point) bool {
    const color = a.sample(p.x, p.y);
    const around: Neighborhood = .init(p.x, p.y, 1, a.image.size());
    const width = around.x.len();
    const repeated = a.x_mask == 0;
    const row_len = if (repeated) 1 else width;
    const weight = if (repeated) width else 1;
    // At an image edge, one missing neighbour counts as a match. Include
    // the centre in the scan and use one more than the neighbour threshold.
    const required: usize = if (width == 3 and around.y.len() == 3) 4 else 3;
    var count: usize = 0;
    for (around.y.first..around.y.end) |y| {
        const row = a.pixels[a.index(around.x.first, y)..][0..row_len];
        for (row) |sample| {
            count += @intFromBool(value.samePixel(color, sample));
        }
        if (count * weight >= required) return true;
    }
    return false;
}

test "sibling count includes a clipped edge and repeats virtual backdrop columns" {
    const white: Pixel = @splat(255);
    const ink: Pixel = .{ 0, 0, 0, 255 };
    const width = 3;
    var pixels: [width * width]Pixel = @splat(white);
    const raster: Raster = .{
        .image = .{ .width = width, .height = width, .pixels = &pixels },
        .left = 0,
        .top = 0,
        .width = width,
        .height = width,
    };
    const center: Point = .{ .x = 1, .y = 1 };
    pixels[0] = ink;
    pixels[2] = ink;
    pixels[4] = ink;
    try std.testing.expect(!siblings(SampledRaster.init(raster), center));
    try std.testing.expect(!siblings(SampledRaster.init(raster), .{ .x = 0, .y = 0 }));
    pixels[3] = ink;
    try std.testing.expect(siblings(SampledRaster.init(raster), center));
    try std.testing.expect(siblings(SampledRaster.init(raster), .{ .x = 0, .y = 0 }));

    const margin = raster.marginBackdrop();
    pixels[0] = white;
    try std.testing.expect(!siblings(SampledRaster.init(margin), center));
    pixels[0] = ink;
    try std.testing.expect(siblings(SampledRaster.init(margin), center));
}

test "antialiasing retains the first equally bright extremum" {
    const width = 5;
    const black: Pixel = .{ 0, 0, 0, 255 };
    var pixels: [width * width]Pixel = undefined;
    for (&pixels, 0..) |*sample, index| {
        const level: u8 = @intCast(40 + index * 4);
        sample.* = .{ level, level, level, 255 };
    }
    pixels[width + 1] = black;
    pixels[width + 3] = black;
    pixels[3 * width + 2] = @splat(255);
    for (0..3) |y| pixels[y * width + width - 1] = black;
    const raster = SampledRaster.init(.{
        .image = .{ .width = width, .height = width, .pixels = &pixels },
        .left = 0,
        .top = 0,
        .width = width,
        .height = width,
    });
    try std.testing.expect(!antialiased(raster, raster, 2, 2));
    for (0..width) |y| std.mem.reverse(Pixel, pixels[y * width ..][0..width]);
    try std.testing.expect(antialiased(raster, raster, 2, 2));
}

test {
    std.testing.refAllDecls(@This());
}
