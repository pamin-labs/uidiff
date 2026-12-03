//! Coverage that anti-aliasing redistributes around an edge: clearing it from
//! moved rows and recognizing it on rows that stayed.
const std = @import("std");
const value = @import("../../value.zig");
const mask = @import("../mask.zig");
const distance = @import("distance.zig");
const Pixel = value.Pixel;
const Raster = @import("raster.zig").Raster;
const SampledRaster = @import("raster.zig").SampledRaster;
const Neighborhood = @import("raster.zig").Neighborhood;

/// Neighboring samples that can establish the shared palette of a moved edge.
pub const moved_radius_px = 6;
/// A channel delta this many times smaller than the edge contrast is coverage.
const divisor = 3;
const blend_rounding = 2;
const min_recolored_stroke_px = 9;

/// Removes local redistributions of coverage from aligned moved rows.
/// Retains the full extent of a uniform stroke recolor with a flagged pixel.
pub fn clearMovedCoverage(before_raster: Raster, after_raster: Raster, y: usize, cells: []mask.Cell) void {
    const before = SampledRaster.init(before_raster);
    const after = SampledRaster.init(after_raster);
    var changed: mask.Cells = .{ .cells = cells, .state = .changed };
    while (changed.next()) |index| {
        const x = index % before.width;
        const row_y = y + @divFloor(index, before.width);
        if (redistributedCoverage(before, after, x, row_y)) {
            cells[index] = .clear;
        } else if (recoloredStroke(before.row(row_y), after.row(row_y), x)) |stroke| {
            // A uniform color change along an aliased stroke can be
            // interrupted in the mask where it crosses nearby glyphs.
            const row_start = index - x;
            @memset(cells[row_start + stroke.x ..][0..stroke.width], .changed);
            changed.skipTo(row_start + stroke.end());
        }
    }
}

/// Returns the larger of the two rasters' edge contrasts at (x, y).
pub fn pairContrast(before: SampledRaster, after: SampledRaster, x: usize, y: usize) i32 {
    return @max(edgeContrast(before, x, y), edgeContrast(after, x, y));
}

/// Reports whether a largest channel delta is small enough beside an edge's
/// contrast to be coverage the edge redistributes.
pub fn withinContrast(delta_max: i32, contrast: i32) bool {
    return delta_max * divisor <= contrast;
}

/// Reports whether the change at (x, y) only redistributes coverage within
/// its neighborhood in both images, for rows that did not move.
pub fn stationaryCoverage(before: SampledRaster, after: SampledRaster, x: usize, y: usize) bool {
    const image_x = before.x + x;
    const image_y = before.y + y;
    const pair: value.Pair = .{ .before = before.image, .after = after.image };
    const around: Neighborhood = .init(image_x, image_y, moved_radius_px, pair.common());
    const origin_x = around.x.first;
    const origin_y = around.y.first;
    const width = around.x.len();
    const height = around.y.len();
    const before_around = SampledRaster.init(.{ .image = before.image, .x = origin_x, .y = origin_y, .width = width, .height = height });
    const after_around = SampledRaster.init(.{ .image = after.image, .x = origin_x, .y = origin_y, .width = width, .height = height });
    return redistributedCoverage(before_around, after_around, image_x - origin_x, image_y - origin_y);
}

// Returns the largest channel contrast across the edge on the sample's own
// row. A nearby darker stroke must not lend its contrast to a lighter stroke.
fn edgeContrast(raster: SampledRaster, x: usize, y: usize) i32 {
    const cx = raster.x + x;
    const cy = raster.y + y;
    const middle = raster.sample(cx, cy);
    var min = middle;
    var max = middle;
    const columns: Neighborhood.Interval = .around(cx, 2, raster.image.width);
    for (columns.first..columns.end) |nx| {
        const sample = raster.sample(nx, cy);
        inline for (0..3) |c| {
            min[c] = @min(min[c], sample[c]);
            max[c] = @max(max[c], sample[c]);
        }
    }
    var contrast: i32 = 0;
    inline for (0..3) |c| contrast = @max(contrast, @as(i32, max[c]) - min[c]);
    return contrast;
}

fn recoloredStroke(before_row: []const Pixel, after_row: []const Pixel, x: usize) ?value.ColumnRange {
    const old = before_row[x];
    const new = after_row[x];
    if (!value.bothOpaque(old, new) or distance.channelDelta(old, new) <= distance.faint_speck_delta) return null;
    var left = x;
    while (left > 0 and value.samePixel(before_row[left - 1], old) and value.samePixel(after_row[left - 1], new)) left -= 1;
    var right = x + 1;
    while (right < before_row.len and value.samePixel(before_row[right], old) and value.samePixel(after_row[right], new)) right += 1;
    return if (right - left >= min_recolored_stroke_px) .{ .x = left, .width = right - left } else null;
}

fn redistributedCoverage(before: SampledRaster, after: SampledRaster, x: usize, y: usize) bool {
    const old = before.at(x, y);
    const new = after.at(x, y);
    if (!value.bothOpaque(old, new)) return false;

    const delta_max = distance.channelDelta(old, new);
    if (!withinContrast(delta_max, pairContrast(before, after, x, y)) or
        !coverageEdge(before, x, y, old) or !coverageEdge(after, x, y, new)) return false;

    const around: Neighborhood = .init(x, y, moved_radius_px, .{ .width = before.width, .height = before.height });
    var dark: Pixel = undefined;
    var light: Pixel = undefined;
    var min: i32 = 3 * 255 + 1;
    var max: i32 = -1;
    var gained: i32 = 0;
    var lost: i32 = 0;
    for (around.y.first..around.y.end) |ny| {
        const before_row = before.row(ny);
        const after_row = after.row(ny);
        for (before_row[around.x.first..around.x.end], after_row[around.x.first..around.x.end]) |old_neighbor, new_neighbor| {
            if (!value.bothOpaque(old_neighbor, new_neighbor)) continue;
            if (!value.samePixel(old_neighbor, new_neighbor)) {
                const difference = distance.brightness(new_neighbor) - distance.brightness(old_neighbor);
                gained += @max(0, difference);
                lost -= @min(0, difference);
            } else {
                const level = distance.brightness(old_neighbor);
                if (level < min) {
                    min = level;
                    dark = old_neighbor;
                }
                if (level > max) {
                    max = level;
                    light = old_neighbor;
                }
            }
        }
    }

    // A changed fill or stroke weight produces a net gain or loss of ink.
    // A coverage change near an edge largely redistributes it.
    if (max <= min or @min(gained, lost) * 3 < @max(gained, lost)) return false;
    var channel_index: usize = 0;
    var max_contrast: i32 = 0;
    inline for (0..3) |c| {
        const contrast = @as(i32, light[c]) - dark[c];
        if (contrast > max_contrast) {
            max_contrast = contrast;
            channel_index = c;
        }
    }
    if (!withinContrast(delta_max, max_contrast)) return false;
    return coverageBlend(old, dark, light, channel_index, max_contrast) and coverageBlend(new, dark, light, channel_index, max_contrast);
}

fn coverageEdge(raster: SampledRaster, x: usize, y: usize, center: Pixel) bool {
    const around: Neighborhood = .init(x, y, 1, .{ .width = raster.width, .height = raster.height });
    for (around.y.first..around.y.end) |ny| {
        for (raster.row(ny)[around.x.first..around.x.end]) |pixel_value| {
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
    const y = @divFloor(height, 2);
    const edge_x = 5;
    const left = y * width + edge_x;
    const right = left + 2;
    const background: Pixel = .{ 244, 244, 244, 255 };
    const ink: Pixel = .{ 64, 64, 64, 255 };
    const lower: Pixel = .{ 124, 124, 124, 255 };
    const higher: Pixel = .{ 164, 164, 164, 255 };
    var before_pixels: [width * height]Pixel = @splat(background);
    for (0..height) |row| before_pixels[row * width + edge_x ..][0..3].* = .{ lower, ink, higher };
    const a: Raster = .{ .image = .{ .width = width, .height = height, .pixels = &before_pixels }, .x = 0, .y = 0, .width = width, .height = height };
    for ([_]Pixel{ lower, higher }, [_]mask.Cell{ .clear, .changed }) |right_edge, expected| {
        var after_pixels = before_pixels;
        for (0..height) |row| after_pixels[row * width + edge_x ..][0..3].* = .{ higher, ink, right_edge };
        var b = a;
        b.image.pixels = &after_pixels;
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
