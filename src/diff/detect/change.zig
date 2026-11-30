//! Whether one pixel past the colour threshold is a real change, speck noise
//! that needs support, or coverage to ignore.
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
const mask = @import("../mask.zig");
const coverage = @import("coverage.zig");
const distance = @import("distance.zig");
const Pixel = value.Pixel;
const antialiased = @import("antialias.zig").antialiased;
const SampledRaster = @import("raster.zig").SampledRaster;
const Neighborhood = @import("raster.zig").Neighborhood;

/// Whether the compared rows sit at the same place in both real images, so
/// coverage around a pixel can be compared in place.
pub const EdgePolicy = enum {
    normal,
    stationary,

    /// Returns the policy for comparing the rows of `a` with those of `b`.
    pub fn of(a: SampledRaster, b: SampledRaster) EdgePolicy {
        return if (a.top == b.top and a.real and b.real) .stationary else .normal;
    }
};

/// Classifies the pixel at (x, y) of two rasters, testing the colour threshold first.
pub fn scalarChange(a: SampledRaster, b: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    // The mask loop bounds x and y to both rasters and their validated pixel count.

    if (!distance.aboveThreshold(a.at(x, y), b.at(x, y), distance.checkerboardIndex(a.image, a.left + x, a.top + y))) return .clear;
    return markChange(a, b, x, y, policy);
}

/// Classifies the pixel at (x, y) of two rasters once it is past the colour threshold.
pub fn markChange(a: SampledRaster, b: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    if (!realChange(a, b, x, y)) return .clear;
    if (policy == .stationary) {
        const old = a.at(x, y);
        const new = b.at(x, y);
        if (value.bothOpaque(old, new)) {
            const delta_max = distance.channelDelta(old, new);
            // Isolated changes at the edge of the colour threshold are
            // speck noise even on a flat field.
            if (delta_max <= distance.faint_speck_delta) return .needs_support;
            const difference = delta_max * coverage.divisor;
            if (difference <= 255 and difference <= @max(coverage.edgeContrast(a, x, y), coverage.edgeContrast(b, x, y))) {
                if (coverage.stationaryCoverage(a, b, x, y)) return .clear;
                if (betweenNeighbours(a, x, y, old) and betweenNeighbours(b, x, y, new)) return .needs_support;
            }
        }
    }
    return .changed;
}

fn betweenNeighbours(a: SampledRaster, x: usize, y: usize, color: Pixel) bool {
    const cx = a.left + x;
    const cy = a.top + y;
    const lightness = distance.brightness(color);
    var darker = false;
    var lighter = false;
    const around: Neighborhood = .init(cx, cy, 1, a.image.size());
    for (around.y.first..around.y.end) |ny| {
        for (around.x.first..around.x.end) |nx| {
            const neighbour = a.sample(nx, ny);
            if (!value.isOpaquePixel(neighbour)) continue;
            const level = distance.brightness(neighbour);
            darker = darker or level < lightness;
            lighter = lighter or level > lightness;
            if (darker and lighter) return true;
        }
    }
    return false;
}

fn realChange(a: SampledRaster, b: SampledRaster, x: usize, y: usize) bool {
    if (!antialiased(a, b, x, y) and !antialiased(b, a, x, y)) return true;
    const contrast = @max(coverage.edgeContrast(a, x, y), coverage.edgeContrast(b, x, y));
    if (distance.channelDelta(a.at(x, y), b.at(x, y)) * coverage.divisor <= contrast) return false;
    // Preserve solid stroke edits that touch an anti-aliased edge.
    if (straightStroke(a, x, y) and straightStroke(b, x, y)) return true;
    if (!a.real or !b.real) return false;
    return solidPatch(a, b, x, y, contrast) or solidPatch(b, a, x, y, contrast);
}

fn solidPatch(a: SampledRaster, b: SampledRaster, x: usize, y: usize, contrast: i32) bool {
    const color = a.at(x, y);
    if (!value.isOpaquePixel(color)) return false;
    const left: usize = if (@min(a.left, b.left) + x != 0) 1 else 0;
    const above: usize = if (@min(a.top, b.top) + y != 0) 1 else 0;
    const right = @intFromBool(x + 1 < @min(a.image.width - a.left, b.image.width - b.left));
    const below = @intFromBool(y + 1 < @min(a.image.height - a.top, b.image.height - b.top));
    for (0..above + below) |dy| {
        for (0..left + right) |dx| {
            const ax = a.left + x + dx - left;
            const ay = a.top + y + dy - above;
            const bx = b.left + x + dx - left;
            const by = b.top + y + dy - above;
            if (changedPatch(a, b, ax, ay, bx, by, color, contrast)) return true;
        }
    }
    return false;
}

fn changedPatch(a: SampledRaster, b: SampledRaster, ax: usize, ay: usize, bx: usize, by: usize, color: Pixel, contrast: i32) bool {
    for (0..2) |dy| {
        for (0..2) |dx| {
            if (!value.samePixel(a.sample(ax + dx, ay + dy), color) or
                distance.channelDelta(color, b.sample(bx + dx, by + dy)) * coverage.divisor <= contrast) return false;
        }
    }
    return true;
}

fn straightStroke(a: SampledRaster, x: usize, y: usize) bool {
    const cx = a.left + x;
    const cy = a.top + y;
    if (cy == 0 or cy + 1 == a.image.height) return false;
    const p = a.sample(cx, cy);
    return value.isOpaquePixel(p) and (value.samePixel(p, a.sample(cx, cy - 1)) or value.samePixel(p, a.sample(cx, cy + 1)));
}

test {
    std.testing.refAllDecls(@This());
}
