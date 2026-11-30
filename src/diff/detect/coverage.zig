//! Coverage that anti-aliasing redistributes around an edge: clearing it from
//! moved rows and recognising it on rows that stayed.
const std = @import("std");
const value = @import("../../value.zig");
const mask = @import("../mask.zig");
const distance = @import("distance.zig");
const Pixel = value.Pixel;
const Raster = @import("raster.zig").Raster;
const SampledRaster = @import("raster.zig").SampledRaster;

/// Neighboring samples that can establish the shared palette of a moved edge.
pub const moved_coverage_radius = 6;
/// A channel delta this many times smaller than the edge contrast is coverage.
pub const coverage_divisor = 3;
const blend_rounding = 2;
const min_recoloured_stroke = 9;

/// Removes local redistributions of coverage from aligned moved rows.
/// Retains the full extent of a uniform stroke recolour with a flagged pixel.
pub fn clearMovedCoverage(before: Raster, after: Raster, top: usize, cells: []mask.Cell) void {
    const a = SampledRaster.init(before);
    const b = SampledRaster.init(after);
    var start: usize = 0;
    while (mask.nextCell(cells, start, .changed)) |index| {
        const x = index % a.width;
        const y = top + index / a.width;
        start = index + 1;
        if (redistributedCoverage(a, b, x, y)) {
            cells[index] = .clear;
        } else if (recolouredStroke(a.row(y), b.row(y), x)) |stroke| {
            // A uniform colour change along an aliased stroke can be
            // interrupted in the mask where it crosses nearby glyphs.
            const row_start = index - x;
            @memset(cells[row_start + stroke[0] .. row_start + stroke[1]], .changed);
            start = row_start + stroke[1];
        }
    }
}

/// Returns the largest channel contrast across the edge on the sample's own
/// row. A nearby darker stroke must not lend its contrast to a lighter stroke.
pub fn edgeContrast(a: SampledRaster, x: usize, y: usize) i32 {
    const cx = a.left + x;
    const cy = a.top + y;
    const middle = a.sample(cx, cy);
    var min = middle;
    var max = middle;
    for (cx -| 2..@min(cx + 3, a.image.width)) |nx| {
        const sample = a.sample(nx, cy);
        inline for (0..3) |c| {
            min[c] = @min(min[c], sample[c]);
            max[c] = @max(max[c], sample[c]);
        }
    }
    var contrast: i32 = 0;
    inline for (0..3) |c| contrast = @max(contrast, @as(i32, max[c]) - min[c]);
    return contrast;
}

/// Reports whether the change at (x, y) only redistributes coverage within
/// its neighbourhood in both images, for rows that did not move.
pub fn stationaryCoverage(a: SampledRaster, b: SampledRaster, x: usize, y: usize) bool {
    const old_x = a.left + x;
    const old_y = a.top + y;
    const left = old_x -| moved_coverage_radius;
    const top = old_y -| moved_coverage_radius;
    const width = @min(old_x + moved_coverage_radius + 1, a.image.width, b.image.width) - left;
    const height = @min(old_y + moved_coverage_radius + 1, a.image.height, b.image.height) - top;
    const before = SampledRaster.init(.{ .image = a.image, .left = left, .top = top, .width = width, .height = height });
    const after = SampledRaster.init(.{ .image = b.image, .left = left, .top = top, .width = width, .height = height });
    return redistributedCoverage(before, after, old_x - left, old_y - top);
}

fn recolouredStroke(old: []const Pixel, new: []const Pixel, x: usize) ?[2]usize {
    const before = old[x];
    const after = new[x];
    if (!value.bothOpaque(before, after) or distance.channelDelta(before, after) <= distance.faint_speck_delta) return null;
    var left = x;
    while (left > 0 and value.samePixel(old[left - 1], before) and value.samePixel(new[left - 1], after)) left -= 1;
    var right = x + 1;
    while (right < old.len and value.samePixel(old[right], before) and value.samePixel(new[right], after)) right += 1;
    return if (right - left >= min_recoloured_stroke) .{ left, right } else null;
}

fn redistributedCoverage(a: SampledRaster, b: SampledRaster, x: usize, y: usize) bool {
    const old = a.at(x, y);
    const new = b.at(x, y);
    if (!value.bothOpaque(old, new)) return false;

    const highest_delta = distance.channelDelta(old, new);
    if (highest_delta * coverage_divisor > @max(edgeContrast(a, x, y), edgeContrast(b, x, y)) or
        !coverageEdge(a, x, y, old) or !coverageEdge(b, x, y, new)) return false;

    const x0 = x -| moved_coverage_radius;
    const y0 = y -| moved_coverage_radius;
    const x1 = @min(x + moved_coverage_radius + 1, a.width);
    const y1 = @min(y + moved_coverage_radius + 1, a.height);
    var dark: Pixel = undefined;
    var light: Pixel = undefined;
    var min: i32 = 3 * 255 + 1;
    var max: i32 = -1;
    var gained: i32 = 0;
    var lost: i32 = 0;
    for (y0..y1) |ny| {
        const ar = a.row(ny);
        const br = b.row(ny);
        for (ar[x0..x1], br[x0..x1]) |p, q| {
            if (!value.bothOpaque(p, q)) continue;
            if (!value.samePixel(p, q)) {
                const difference = distance.brightness(q) - distance.brightness(p);
                gained += @max(0, difference);
                lost -= @min(0, difference);
            } else {
                const level = distance.brightness(p);
                if (level < min) {
                    min = level;
                    dark = p;
                }
                if (level > max) {
                    max = level;
                    light = p;
                }
            }
        }
    }

    // A changed fill or stroke weight produces a net gain or loss of ink.
    // A coverage change near an edge largely redistributes it.
    if (max <= min or @min(gained, lost) * 3 < @max(gained, lost)) return false;
    var channel_index: usize = 0;
    var contrast: i32 = 0;
    inline for (0..3) |c| {
        const span = @as(i32, light[c]) - dark[c];
        if (span > contrast) {
            contrast = span;
            channel_index = c;
        }
    }
    if (highest_delta * coverage_divisor > contrast) return false;
    return coverageBlend(old, dark, light, channel_index, contrast) and coverageBlend(new, dark, light, channel_index, contrast);
}

fn coverageEdge(raster: SampledRaster, x: usize, y: usize, center: Pixel) bool {
    for (y -| 1..@min(y + 2, raster.height)) |ny| {
        for (raster.row(ny)[x -| 1..@min(x + 2, raster.width)]) |pixel_value| {
            if (!value.samePixel(center, pixel_value)) return true;
        }
    }
    return false;
}

fn coverageBlend(sample: Pixel, dark: Pixel, light: Pixel, channel_index: usize, contrast: i32) bool {
    const level = @as(i32, sample[channel_index]) - dark[channel_index];
    if (level < -blend_rounding or level > contrast + blend_rounding) return false;
    inline for (0..3) |c| {
        const actual = (@as(i32, sample[c]) - dark[c]) * contrast;
        const expected = (@as(i32, light[c]) - dark[c]) * level;
        if (@abs(actual - expected) > blend_rounding * contrast) return false;
    }
    return true;
}

test "moved coverage clears a balanced edge redraw and keeps a stroke weight edit" {
    const width = 13;
    const height = 8;
    const y = height / 2;
    const edge_x = 5;
    const left = y * width + edge_x;
    const right = left + 2;
    const background: Pixel = .{ 244, 244, 244, 255 };
    const ink: Pixel = .{ 64, 64, 64, 255 };
    const lower: Pixel = .{ 124, 124, 124, 255 };
    const higher: Pixel = .{ 164, 164, 164, 255 };
    var old: [width * height]Pixel = @splat(background);
    for (0..height) |row| old[row * width + edge_x ..][0..3].* = .{ lower, ink, higher };
    const a: Raster = .{ .image = .{ .width = width, .height = height, .pixels = &old }, .left = 0, .top = 0, .width = width, .height = height };
    for ([_]Pixel{ lower, higher }, [_]mask.Cell{ .clear, .changed }) |right_edge, expected| {
        var new = old;
        for (0..height) |row| new[row * width + edge_x ..][0..3].* = .{ higher, ink, right_edge };
        var b = a;
        b.image.pixels = &new;
        var cells: [width * height]mask.Cell = @splat(.clear);
        cells[left] = .changed;
        cells[right] = if (value.samePixel(higher, right_edge)) .clear else .changed;
        clearMovedCoverage(a, b, 0, &cells);
        try std.testing.expectEqual(expected, cells[left]);
        try std.testing.expectEqual(mask.Cell.clear, cells[right]);
    }
}

test {
    std.testing.refAllDecls(@This());
}
