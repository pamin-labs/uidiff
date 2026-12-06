//! Writes the change mask over validated image bands: SIMD lanes settle the
//! common cases, and the parts in `detect/` classify each remaining pixel.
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
const mask = @import("mask.zig");
const Pixel = value.Pixel;
const lanes = value.pixel_lanes;
const change = @import("detect/change.zig");
const coverage = @import("detect/coverage.zig");
const distance = @import("detect/distance.zig");
const SampledRaster = @import("detect/raster.zig").SampledRaster;

/// A strided crop or a virtual backdrop over an image.
pub const Raster = @import("detect/raster.zig").Raster;
/// Reports whether two pixels differ beyond the color threshold.
pub const aboveThreshold = distance.aboveThreshold;
/// Returns the Pixelmatch checkerboard index of the pixel at (x, y): its RGBA
/// byte offset in `image`, which picks the backdrop of a translucent sample.
pub const checkerboardIndex = distance.checkerboardIndex;
/// Returns the largest absolute difference across the color channels.
pub const channelDelta = distance.channelDelta;
/// Neighboring samples that can establish the shared palette of a moved edge.
pub const moved_coverage_radius_px = coverage.moved_radius_px;
/// Removes local redistributions of coverage from aligned moved rows.
/// Retains the full extent of a uniform stroke recolor with a flagged pixel.
pub const clearMovedCoverage = coverage.clearMovedCoverage;

/// Which lanes writeChangedLanes classifies: ones already past the color
/// threshold, or ones that only differ.
const Classifier = enum { past_threshold, differing };
const LaneBits = @Int(.unsigned, lanes);
/// One vector step of pixels.
const LanePixels = [lanes]Pixel;
const LaneCells = [lanes]mask.Cell;
const ColorLanes = @Vector(lanes, f32);

/// Writes one byte per pixel for the requested rows and reports whether any changed.
pub fn writeMask(before_raster: Raster, after_raster: Raster, y: usize, height: usize, out: []mask.Cell) bool {
    const before = SampledRaster.init(before_raster);
    const after = SampledRaster.init(after_raster);
    var found = false;
    const policy: change.EdgePolicy = .of(before, after);
    for (y..y + height) |row_y| {
        const before_row = before.row(row_y);
        const after_row = after.row(row_y);
        const output = out[(row_y - y) * before.width ..][0..before.width];
        // Aligned bands are usually unchanged across the entire row.
        if (before_row.len == after_row.len and value.sameRun(before_row, after_row)) {
            @memset(output, .clear);
            continue;
        }
        const end = output.len - output.len % lanes;
        const before_blocks = std.mem.bytesAsSlice(LanePixels, std.mem.sliceAsBytes(before_row[0..end]));
        const mask_blocks = std.mem.bytesAsSlice(LaneCells, std.mem.sliceAsBytes(output[0..end]));
        if (after_row.len == 1) {
            if (maskBackdrop(before, after, before_row, after_row, before_blocks, mask_blocks, row_y, policy)) found = true;
        } else {
            const after_blocks = std.mem.bytesAsSlice(LanePixels, std.mem.sliceAsBytes(after_row[0..end]));
            for (before_blocks, after_blocks, mask_blocks, 0..) |*before_block, *after_block, *cells, block| {
                const x = block * lanes;
                const old = value.loadLanes(before_block);
                const new = value.loadLanes(after_block);
                const equal = old == new;
                if (@reduce(.And, equal)) {
                    cells.* = @splat(.clear);
                    continue;
                }

                if (changedLanes(before, after, before_row, after_row, old, new, equal, x, row_y, policy, cells)) found = true;
            }
        }
        for (output[end..], end..) |*cell, x| {
            cell.* = change.scalarChange(before, after, x, row_y, policy);
            found = found or cell.* != .clear;
        }
    }
    return found;
}

fn maskBackdrop(before: SampledRaster, after: SampledRaster, before_row: []const Pixel, after_row: []const Pixel, before_blocks: []const LanePixels, out: []LaneCells, y: usize, policy: change.EdgePolicy) bool {
    const fill: @Vector(lanes, u32) = @splat(@bitCast(after_row[0]));
    var found = false;
    for (before_blocks, out, 0..) |*row, *cells, block| {
        const packed_pixels = value.loadLanes(row);
        const equal = packed_pixels == fill;
        if (@reduce(.And, equal)) {
            cells.* = @splat(.clear);
        } else if (changedLanes(before, after, before_row, after_row, packed_pixels, fill, equal, block * lanes, y, policy, cells)) found = true;
    }
    return found;
}

fn changedLanes(before: SampledRaster, after: SampledRaster, before_row: []const Pixel, after_row: []const Pixel, old: @Vector(lanes, u32), new: @Vector(lanes, u32), equal: @Vector(lanes, bool), x: usize, y: usize, policy: change.EdgePolicy, cells: *LaneCells) bool {
    if (@reduce(.And, selectBool(lanes, equal, value.opaqueLanes(old & new)))) {
        const r = channel(lanes, old, 0) - channel(lanes, new, 0);
        const g = channel(lanes, old, 1) - channel(lanes, new, 1);
        const blue = channel(lanes, old, 2) - channel(lanes, new, 2);
        const candidates = distance.yiq(ColorLanes, r, g, blue) > distance.constant(ColorLanes, distance.max_delta);
        // Every lane past the threshold in flat rows is marked changed. In
        // stationary rows this skips classifyCell's faint-speck and
        // stationary-coverage rules; output on the 115 benchmark pairs is
        // unchanged.
        if (@reduce(.And, candidates) and flatLanes(before, before_row, old, x, y) and flatLanes(after, after_row, new, x, y)) {
            cells.* = @splat(.changed);
            return true;
        }
        return writeChangedLanes(before, after, x, y, policy, .past_threshold, value.laneBits(lanes, candidates), cells);
    } else {
        const different = @select(bool, equal, @as(@Vector(lanes, bool), @splat(false)), @as(@Vector(lanes, bool), @splat(true)));
        return writeChangedLanes(before, after, x, y, policy, .differing, value.laneBits(lanes, different), cells);
    }
}

// A runtime classifier, so both callers can share one function where a
// comptime one would compile two. Cold because it runs only for lanes the
// vector checks leave unsettled. Dropping noinline measured identical; see
// PR #116.
fn writeChangedLanes(before: SampledRaster, after: SampledRaster, x: usize, y: usize, policy: change.EdgePolicy, classifier: Classifier, bits: LaneBits, output: *[lanes]mask.Cell) bool {
    @branchHint(.cold);
    output.* = @splat(.clear);
    var remaining = bits;
    var changed = false;
    while (remaining != 0) {
        const lane = @ctz(remaining);
        remaining &= remaining - 1;
        const cell = switch (classifier) {
            .past_threshold => change.classifyCell(before, after, x + lane, y, policy),
            .differing => change.scalarChange(before, after, x + lane, y, policy),
        };
        output[lane] = cell;
        changed = changed or cell != .clear;
    }
    return changed;
}

// Three equal neighbors rule out anti-aliasing. Check all lanes together
// in the interior of solid fills and leave crop edges to the full check.
// Inline because a call measured more instructions on the aarch64-macos
// JSON stream with Zig 0.17.1; see PR #90.
inline fn flatLanes(raster: SampledRaster, row: []const Pixel, center: @Vector(lanes, u32), x: usize, y: usize) bool {
    if (x == 0 or x + lanes == raster.width) return false;
    if (row.len != 1 and
        (!value.sameLanes(center, row[x - 1 ..][0..lanes]) or
            !value.sameLanes(center, row[x + 1 ..][0..lanes]))) return false;
    return (y > 0 and sameLanesInRow(center, raster.row(y - 1), x)) or
        (y + 1 < raster.height and sameLanesInRow(center, raster.row(y + 1), x));
}

// A one-pixel row is a virtual backdrop: every lane reads its pixel.
fn sameLanesInRow(center: @Vector(lanes, u32), row: []const Pixel, x: usize) bool {
    if (row.len == 1) return @reduce(.And, center == @as(@Vector(lanes, u32), @splat(@bitCast(row[0]))));
    return value.sameLanes(center, row[x..][0..lanes]);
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

test "mask handles one pixel and a vector tail on the last cropped row" {
    const white: Pixel = @splat(255);
    const black: Pixel = .{ 0, 0, 0, 255 };
    const before: [2 * (lanes + 1)]Pixel = @splat(white);
    var after = before;
    after[lanes + 1] = black;
    after[after.len - 1] = .{ 0, 0, 0, 128 };
    var output: [lanes + 1]mask.Cell = undefined;
    const before_raster: Raster = .{ .image = .{ .width = lanes + 1, .height = 2, .pixels = &before }, .x = 0, .y = 0, .width = lanes + 1, .height = 2 };
    var after_raster = before_raster;
    after_raster.image.pixels = &after;
    try std.testing.expect(writeMask(before_raster, after_raster, 1, 1, &output));
    // The first pixel and the vector tail changed; every pixel between did not.
    var expected: [lanes + 1]mask.Cell = @splat(.clear);
    expected[0] = .changed;
    expected[lanes] = .changed;
    try std.testing.expectEqualSlices(mask.Cell, &expected, &output);
    const before_pixel_raster: Raster = .{ .image = .{ .width = 1, .height = 1, .pixels = &.{white} }, .x = 0, .y = 0, .width = 1, .height = 1 };
    var after_pixel_raster = before_pixel_raster;
    after_pixel_raster.image.pixels = &.{black};
    try std.testing.expect(writeMask(before_pixel_raster, after_pixel_raster, 0, 1, output[0..1]));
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
    const backdrop_pixels: [width * height]Pixel = @splat(white);
    const raster: Raster = .{
        .image = .{ .width = width, .height = height, .pixels = &pixels },
        .x = 0,
        .y = 0,
        .width = width,
        .height = height,
    };
    var backdrop = raster;
    backdrop.image.pixels = &backdrop_pixels;
    var rows: [pixels.len]mask.Cell = undefined;
    try std.testing.expect(writeMask(raster, backdrop.rowBackdrop(backdrop_pixels[0..width]), 0, height, &rows));
    var columns: [pixels.len]mask.Cell = undefined;
    try std.testing.expect(writeMask(raster, backdrop.marginBackdrop(), 0, height, &columns));
    try std.testing.expectEqualSlices(mask.Cell, &rows, &columns);
}

test {
    std.testing.refAllDecls(@This());
}
