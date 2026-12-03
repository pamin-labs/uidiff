//! Whether one pixel past the color threshold is a real change, speck noise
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
    /// Symmetric: swapping the two rasters gives the same policy.
    pub fn of(a: SampledRaster, b: SampledRaster) EdgePolicy {
        return if (a.y == b.y and a.real and b.real) .stationary else .normal;
    }
};

/// Classifies the pixel at (x, y) of two rasters, testing the color threshold first.
pub fn scalarChange(before: SampledRaster, after: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    // The mask loop bounds x and y to both rasters and their validated pixel count.

    if (!distance.aboveThreshold(before.at(x, y), after.at(x, y), distance.checkerboardIndex(before.image, before.x + x, before.y + y))) return .clear;
    return classifyCell(before, after, x, y, policy);
}

/// Classifies the pixel at (x, y) of two rasters once it is past the color threshold.
pub fn classifyCell(before: SampledRaster, after: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    if (!realChange(before, after, x, y)) return .clear;
    if (policy == .stationary) {
        const old = before.at(x, y);
        const new = after.at(x, y);
        if (value.bothOpaque(old, new)) {
            const delta_max = distance.channelDelta(old, new);
            // Isolated changes at the edge of the color threshold are
            // speck noise even on a flat field.
            if (delta_max <= distance.faint_speck_delta) return .needs_support;
            // An edge contrast is at most 255, so the first test only skips
            // reading the contrast for a delta that cannot be coverage.
            if (coverage.withinContrast(delta_max, 255) and coverage.withinContrast(delta_max, coverage.pairContrast(before, after, x, y))) {
                if (coverage.stationaryCoverage(before, after, x, y)) return .clear;
                if (betweenNeighbors(before, x, y, old) and betweenNeighbors(after, x, y, new)) return .needs_support;
            }
        }
    }
    return .changed;
}

fn betweenNeighbors(raster: SampledRaster, x: usize, y: usize, color: Pixel) bool {
    const cx = raster.x + x;
    const cy = raster.y + y;
    const lightness = distance.brightness(color);
    var darker = false;
    var lighter = false;
    const around: Neighborhood = .init(cx, cy, 1, raster.image.size());
    for (around.y.first..around.y.end) |ny| {
        for (around.x.first..around.x.end) |nx| {
            const neighbor = raster.sample(nx, ny);
            if (!value.isOpaquePixel(neighbor)) continue;
            const level = distance.brightness(neighbor);
            darker = darker or level < lightness;
            lighter = lighter or level > lightness;
            if (darker and lighter) return true;
        }
    }
    return false;
}

fn realChange(before: SampledRaster, after: SampledRaster, x: usize, y: usize) bool {
    if (!antialiased(before, after, x, y) and !antialiased(after, before, x, y)) return true;
    const contrast = coverage.pairContrast(before, after, x, y);
    if (coverage.withinContrast(distance.channelDelta(before.at(x, y), after.at(x, y)), contrast)) return false;
    // Preserve solid stroke edits that touch an anti-aliased edge.
    if (straightStroke(before, x, y) and straightStroke(after, x, y)) return true;
    if (!before.real or !after.real) return false;
    return solidPatch(before, after, x, y, contrast) or solidPatch(after, before, x, y, contrast);
}

fn solidPatch(raster: SampledRaster, other: SampledRaster, x: usize, y: usize, contrast: i32) bool {
    const color = raster.at(x, y);
    if (!value.isOpaquePixel(color)) return false;
    const left: usize = if (@min(raster.x, other.x) + x != 0) 1 else 0;
    const above: usize = if (@min(raster.y, other.y) + y != 0) 1 else 0;
    const right = @intFromBool(x + 1 < @min(raster.image.width - raster.x, other.image.width - other.x));
    const below = @intFromBool(y + 1 < @min(raster.image.height - raster.y, other.image.height - other.y));
    for (0..above + below) |dy| {
        for (0..left + right) |dx| {
            const raster_x = raster.x + x + dx - left;
            const raster_y = raster.y + y + dy - above;
            const other_x = other.x + x + dx - left;
            const other_y = other.y + y + dy - above;
            if (changedPatch(raster, other, raster_x, raster_y, other_x, other_y, color, contrast)) return true;
        }
    }
    return false;
}

fn changedPatch(raster: SampledRaster, other: SampledRaster, raster_x: usize, raster_y: usize, other_x: usize, other_y: usize, color: Pixel, contrast: i32) bool {
    for (0..2) |dy| {
        for (0..2) |dx| {
            if (!value.samePixel(raster.sample(raster_x + dx, raster_y + dy), color) or
                coverage.withinContrast(distance.channelDelta(color, other.sample(other_x + dx, other_y + dy)), contrast)) return false;
        }
    }
    return true;
}

fn straightStroke(raster: SampledRaster, x: usize, y: usize) bool {
    const cx = raster.x + x;
    const cy = raster.y + y;
    if (cy == 0 or cy + 1 == raster.image.height) return false;
    const center = raster.sample(cx, cy);
    return value.isOpaquePixel(center) and (value.samePixel(center, raster.sample(cx, cy - 1)) or value.samePixel(center, raster.sample(cx, cy + 1)));
}

test {
    std.testing.refAllDecls(@This());
}
