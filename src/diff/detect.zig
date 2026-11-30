//! SIMD color comparison and anti-aliasing detection over validated image bands.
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
const value = @import("../value.zig");
const pixel = @import("pixel.zig");
const mask = @import("mask.zig");
const Pixel = value.Pixel;
const lanes = value.pixel_lanes;
const antialiased = @import("detect/antialias.zig").antialiased;
const coverage = @import("detect/coverage.zig");
const distance = @import("detect/distance.zig");
const SampledRaster = @import("detect/raster.zig").SampledRaster;

/// A strided crop or a virtual backdrop over an image.
pub const Raster = @import("detect/raster.zig").Raster;
/// Reports whether two pixels differ beyond the colour threshold.
pub const aboveThreshold = distance.aboveThreshold;
/// Returns the Pixelmatch checkerboard index of the pixel at (x, y): its RGBA
/// byte offset in `image`, which picks the backdrop of a translucent sample.
pub const checkerboardIndex = distance.checkerboardIndex;
/// Neighboring samples that can establish the shared palette of a moved edge.
pub const moved_coverage_radius = coverage.moved_coverage_radius;
/// Removes local redistributions of coverage from aligned moved rows.
/// Retains the full extent of a uniform stroke recolour with a flagged pixel.
pub const clearMovedCoverage = coverage.clearMovedCoverage;

const EdgePolicy = enum { normal, stationary };
/// Which lanes writeChangedLanes classifies: ones already past the colour
/// threshold, or ones that only differ.
const Classifier = enum { past_threshold, differing };
const LaneBits = @Int(.unsigned, lanes);
/// One vector step of pixels; pixel.zig's blocks are 16 pixels.
const LanePixels = [lanes]Pixel;
const LaneCells = [lanes]mask.Cell;
const ColorLanes = @Vector(lanes, f32);

/// Writes one byte per pixel for the requested rows and reports whether any changed.
pub fn writeMask(before: Raster, after: Raster, top: usize, rows: usize, out: []mask.Cell) bool {
    const a = SampledRaster.init(before);
    const b = SampledRaster.init(after);
    var found = false;
    const policy: EdgePolicy = if (a.top == b.top and a.real and b.real) .stationary else .normal;
    for (top..top + rows) |y| {
        const old = a.row(y);
        const new = b.row(y);
        const output = out[(y - top) * a.width ..][0..a.width];
        // Aligned bands are usually unchanged across the entire row.
        if (old.len == new.len and pixel.sameRun(old, new)) {
            @memset(output, .clear);
            continue;
        }
        const end = output.len - output.len % lanes;
        const old_blocks = std.mem.bytesAsSlice(LanePixels, std.mem.sliceAsBytes(old[0..end]));
        const mask_blocks = std.mem.bytesAsSlice(LaneCells, std.mem.sliceAsBytes(output[0..end]));
        if (new.len == 1) {
            if (maskBackdrop(a, b, old, new, old_blocks, mask_blocks, y, policy)) found = true;
        } else {
            const new_blocks = std.mem.bytesAsSlice(LanePixels, std.mem.sliceAsBytes(new[0..end]));
            for (old_blocks, new_blocks, mask_blocks, 0..) |*old_block, *new_block, *cells, block| {
                const x = block * lanes;
                const pa = pixel.load(old_block);
                const pb = pixel.load(new_block);
                const equal = pa == pb;
                if (@reduce(.And, equal)) {
                    cells.* = @splat(.clear);
                    continue;
                }

                if (changedLanes(a, b, old, new, pa, pb, equal, x, y, policy, cells)) found = true;
            }
        }
        for (output[end..], end..) |*cell, x| {
            cell.* = scalarChange(a, b, x, y, policy);
            found = found or cell.* != .clear;
        }
    }
    return found;
}

noinline fn maskBackdrop(a: SampledRaster, b: SampledRaster, old: []const Pixel, new: []const Pixel, before: []const LanePixels, out: []LaneCells, y: usize, policy: EdgePolicy) bool {
    const fill: @Vector(lanes, u32) = @splat(@bitCast(new[0]));
    var found = false;
    for (before, out, 0..) |*row, *cells, block| {
        const packed_pixels = pixel.load(row);
        const equal = packed_pixels == fill;
        if (@reduce(.And, equal)) {
            cells.* = @splat(.clear);
        } else if (changedLanes(a, b, old, new, packed_pixels, fill, equal, block * lanes, y, policy, cells)) found = true;
    }
    return found;
}

noinline fn changedLanes(a: SampledRaster, b: SampledRaster, old: []const Pixel, new: []const Pixel, pa: @Vector(lanes, u32), pb: @Vector(lanes, u32), equal: @Vector(lanes, bool), x: usize, y: usize, policy: EdgePolicy, cells: *LaneCells) bool {
    const fully_opaque = (channelInt(lanes, pa, 3) & channelInt(lanes, pb, 3)) == @as(@Vector(lanes, u32), @splat(255));
    if (@reduce(.And, selectBool(lanes, equal, fully_opaque))) {
        const r = channel(lanes, pa, 0) - channel(lanes, pb, 0);
        const g = channel(lanes, pa, 1) - channel(lanes, pb, 1);
        const blue = channel(lanes, pa, 2) - channel(lanes, pb, 2);
        const candidates = distance.yiq(ColorLanes, r, g, blue) > distance.constant(ColorLanes, distance.max_delta);
        if (@reduce(.And, candidates) and flatLanes(a, old, pa, x, y) and flatLanes(b, new, pb, x, y)) {
            cells.* = @splat(.changed);
            return true;
        }
        return writeChangedLanes(a, b, x, y, policy, .past_threshold, value.laneBits(lanes, candidates), cells);
    } else {
        const different = @select(bool, equal, @as(@Vector(lanes, bool), @splat(false)), @as(@Vector(lanes, bool), @splat(true)));
        return writeChangedLanes(a, b, x, y, policy, .differing, value.laneBits(lanes, different), cells);
    }
}

// Keep the sparse walk out of the hot mask and share one copy between the
// classifiers, which a comptime classifier would duplicate.
noinline fn writeChangedLanes(a: SampledRaster, b: SampledRaster, x: usize, y: usize, policy: EdgePolicy, classifier: Classifier, bits: LaneBits, output: *[lanes]mask.Cell) bool {
    @branchHint(.cold);
    output.* = @splat(.clear);
    var remaining = bits;
    var changed = false;
    while (remaining != 0) {
        const lane = @ctz(remaining);
        remaining &= remaining - 1;
        const cell = switch (classifier) {
            .past_threshold => markChange(a, b, x + lane, y, policy),
            .differing => scalarChange(a, b, x + lane, y, policy),
        };
        output[lane] = cell;
        changed = changed or cell != .clear;
    }
    return changed;
}

// Three equal neighbours rule out anti-aliasing. Check all lanes together
// in the interior of solid fills and leave crop edges to the full check.
inline fn flatLanes(raster: SampledRaster, row: []const Pixel, center: @Vector(lanes, u32), x: usize, y: usize) bool {
    if (x == 0 or x + lanes == raster.width) return false;
    if (row.len != 1 and
        (!pixel.sameLanes(center, row[x - 1 ..][0..lanes]) or
            !pixel.sameLanes(center, row[x + 1 ..][0..lanes]))) return false;
    return (y > 0 and sameLanesInRow(center, raster.row(y - 1), x)) or
        (y + 1 < raster.height and sameLanesInRow(center, raster.row(y + 1), x));
}

// A one-pixel row is a virtual backdrop: every lane reads its pixel.
inline fn sameLanesInRow(center: @Vector(lanes, u32), row: []const Pixel, x: usize) bool {
    if (row.len == 1) return @reduce(.And, center == @as(@Vector(lanes, u32), @splat(@bitCast(row[0]))));
    return pixel.sameLanes(center, row[x..][0..lanes]);
}

fn selectBool(comptime n: usize, a: @Vector(n, bool), b: @Vector(n, bool)) @Vector(n, bool) {
    return @select(bool, a, @as(@Vector(n, bool), @splat(true)), b);
}

fn channelInt(comptime n: usize, pixels: @Vector(n, u32), comptime index: usize) @Vector(n, u32) {
    const shift: u5 = if (@import("builtin").target.cpu.arch.endian() == .little) index * 8 else (3 - index) * 8;
    return (pixels >> @as(@Vector(n, u5), @splat(shift))) & @as(@Vector(n, u32), @splat(255));
}

fn channel(comptime n: usize, pixels: @Vector(n, u32), comptime index: usize) @Vector(n, f32) {
    return @floatFromInt(channelInt(n, pixels, index));
}

fn scalarChange(a: SampledRaster, b: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    // The mask loop bounds x and y to both rasters and their validated pixel count.

    if (!aboveThreshold(a.at(x, y), b.at(x, y), checkerboardIndex(a.image, a.left + x, a.top + y))) return .clear;
    return markChange(a, b, x, y, policy);
}

fn markChange(a: SampledRaster, b: SampledRaster, x: usize, y: usize, policy: EdgePolicy) mask.Cell {
    if (!realChange(a, b, x, y)) return .clear;
    if (policy == .stationary) {
        const old = a.at(x, y);
        const new = b.at(x, y);
        if (value.bothOpaque(old, new)) {
            const delta_max = distance.channelDelta(old, new);
            // Isolated changes at the edge of the colour threshold are
            // speck noise even on a flat field.
            if (delta_max <= distance.faint_speck_delta) return .needs_support;
            const difference = delta_max * coverage.coverage_divisor;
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
    for (cy -| 1..@min(cy + 2, a.image.height)) |ny| {
        for (cx -| 1..@min(cx + 2, a.image.width)) |nx| {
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
    if (distance.channelDelta(a.at(x, y), b.at(x, y)) * coverage.coverage_divisor <= contrast) return false;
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
                distance.channelDelta(color, b.sample(bx + dx, by + dy)) * coverage.coverage_divisor <= contrast) return false;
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

test "mask handles one pixel and a vector tail on the last cropped row" {
    const white: Pixel = @splat(255);
    const black: Pixel = .{ 0, 0, 0, 255 };
    const before: [2 * (lanes + 1)]Pixel = @splat(white);
    var after = before;
    after[lanes + 1] = black;
    after[after.len - 1] = .{ 0, 0, 0, 128 };
    var output: [lanes + 1]mask.Cell = undefined;
    const left: Raster = .{ .image = .{ .width = lanes + 1, .height = 2, .pixels = &before }, .left = 0, .top = 0, .width = lanes + 1, .height = 2 };
    var right = left;
    right.image.pixels = &after;
    try std.testing.expect(writeMask(left, right, 1, 1, &output));
    // The first pixel and the vector tail changed; every pixel between did not.
    var expected: [lanes + 1]mask.Cell = @splat(.clear);
    expected[0] = .changed;
    expected[lanes] = .changed;
    try std.testing.expectEqualSlices(mask.Cell, &expected, &output);
    const a: Raster = .{ .image = .{ .width = 1, .height = 1, .pixels = &.{white} }, .left = 0, .top = 0, .width = 1, .height = 1 };
    var b = a;
    b.image.pixels = &.{black};
    try std.testing.expect(writeMask(a, b, 0, 1, output[0..1]));
    try std.testing.expectEqual(mask.Cell.changed, output[0]);
}

test "repeated rows and repeated columns agree across vector blocks and the tail" {
    const width = 2 * lanes + 1;
    const height = 2;
    const white: Pixel = @splat(255);
    const ink: Pixel = .{ 0, 0, 0, 255 };
    const faded: Pixel = .{ 0, 0, 0, 128 };
    var pixels: [width * height]Pixel = @splat(white);
    @memset(pixels[0..lanes], ink);
    pixels[pixels.len - 1] = faded;
    const backdrop: [width * height]Pixel = @splat(white);
    const a: Raster = .{
        .image = .{ .width = width, .height = height, .pixels = &pixels },
        .left = 0,
        .top = 0,
        .width = width,
        .height = height,
    };
    var b = a;
    b.image.pixels = &backdrop;
    b.background = .{ .row = backdrop[0..width] };
    var rows: [pixels.len]mask.Cell = undefined;
    try std.testing.expect(writeMask(a, b, 0, height, &rows));
    b.background = .margin;
    var columns: [pixels.len]mask.Cell = undefined;
    try std.testing.expect(writeMask(a, b, 0, height, &columns));
    try std.testing.expectEqualSlices(mask.Cell, &rows, &columns);
}

test {
    std.testing.refAllDecls(@This());
}
