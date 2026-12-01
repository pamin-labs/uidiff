//! Finds the shared column span affected by a comparison.
const std = @import("std");
const value = @import("../value.zig");
const pixel = @import("pixel.zig");
const Image = value.Image;
const Pixel = value.Pixel;
const ColumnRange = value.ColumnRange;

/// A changed span and the columns available up to the middle of its gutters.
pub const Group = struct { span: ColumnRange, lane: ColumnRange };

/// Splits the changed interval at strips that are stationary for its full height.
pub const Partition = struct {
    left: usize,
    stationary: []const bool,
    start: usize = 0,
    lane_start: usize = 0,
    extent: usize,

    /// Returns the next changed span between stationary gutters.
    pub fn next(self: *Partition) ?Group {
        const start = std.mem.indexOfScalarPos(bool, self.stationary, self.start, false) orelse return null;
        const first = if (start - self.start >= min_gutter_px) start else self.start;
        self.start = start;
        while (std.mem.indexOfScalarPos(bool, self.stationary, self.start, true)) |at| {
            const end = std.mem.indexOfScalarPos(bool, self.stationary, at + 1, false) orelse self.stationary.len;
            self.start = end;
            if (end - at >= min_gutter_px or end == self.stationary.len) {
                const lane_end = if (end == self.stationary.len) self.extent else self.left + at + (end - at) / 2;
                return self.take(first, at, lane_end);
            }
        }
        self.start = self.stationary.len;
        return self.take(first, self.start, self.extent);
    }

    fn take(self: *Partition, first: usize, end: usize, lane_end: usize) Group {
        const lane = ColumnRange{ .x = self.lane_start, .width = lane_end - self.lane_start };
        self.lane_start = lane_end;
        return .{ .span = .{ .x = self.left + first, .width = end - first }, .lane = lane };
    }
};

/// The narrowest stationary strip that can separate independently moving columns.
pub const min_gutter_px = 16;
// A periodic check avoids scanning the rest of a solid full-width comparison.
const gutter_check_rows = 32;

/// Finds the shared-width interval containing every changed column.
/// Assumes both images are valid and width is at most the narrower one.
pub fn span(pair: value.Pair, width: usize) ColumnRange {
    if (pair.before.height != pair.after.height) return .{ .x = 0, .width = width };
    return spanRows(pair, .{ .x = 0, .width = width }, 0, pair.before.height);
}

/// Finds stationary gutters across common rows and any unchanged extension.
pub fn partition(pair: value.Pair, bounds: ColumnRange, stationary: []bool) Partition {
    @memset(stationary, true);
    const common = pair.common().height;
    for (0..common) |y| {
        setChanged(stationary, pair.before.rowRun(y, bounds), pair.after.rowRun(y, bounds));
        if ((y + 1) % gutter_check_rows == 0 and !hasGutter(stationary)) {
            return .{ .left = bounds.x, .stationary = &.{}, .extent = bounds.x + bounds.width };
        }
    }
    const taller = pair.get(pair.taller());
    const edge = taller.rowRun(common - 1, bounds);
    for (common..taller.height) |y| {
        // A column with new content in the extension is still compared.
        setChanged(stationary, edge, taller.rowRun(y, bounds));
    }
    return .{ .left = bounds.x, .stationary = stationary, .extent = pair.common().width };
}

/// Checks whether an entire band is filled with the same paint. Asserts the
/// band has a row and bounds a column.
pub fn blankBand(source: Image, y: usize, height: usize, bounds: ColumnRange) bool {
    std.debug.assert(height > 0);
    std.debug.assert(bounds.width > 0);
    const head = source.rowRun(y, bounds);
    return pixel.sameRun(head[1..], head[0 .. head.len - 1]) and pixel.sameRows(source, y + 1, height - 1, bounds, head);
}

/// Finds changed columns within a shared, validated rectangle.
pub fn spanRows(pair: value.Pair, bounds: ColumnRange, first: usize, end: usize) ColumnRange {
    const width = bounds.width;
    var left = width;
    var right: usize = 0;
    for (first..end) |y| {
        if (left == 0 and right == width) break;
        const a = pair.before.rowRun(y, bounds);
        const b = pair.after.rowRun(y, bounds);
        if (pixel.findDiff(.first, a[0..left], b[0..left])) |x| {
            left = x;
            right = @max(right, x + 1);
        }
        if (right == 0) continue;
        if (pixel.findDiff(.last, a[right..], b[right..])) |x| right += x + 1;
    }
    return .{ .x = if (right == 0) 0 else bounds.x + left, .width = right -| left };
}

fn setChanged(stationary: []bool, before: []const Pixel, after: []const Pixel) void {
    if (pixel.sameRun(before, after)) return;
    for (stationary, before, after) |*stable, old, new| stable.* = stable.* and value.samePixel(old, new);
}

fn hasGutter(stationary: []const bool) bool {
    var x: usize = 0;
    while (x + min_gutter_px <= stationary.len) {
        const changed = std.mem.findScalarLast(bool, stationary[x..][0..min_gutter_px], false) orelse return true;
        x += changed + 1;
    }
    return false;
}

test "the last row includes both changed edges around a vector tail" {
    const lanes = value.pixel_lanes;
    const white: Pixel = @splat(255);
    const before_pixels: [2 * (lanes + 1)]Pixel = @splat(white);
    var after_pixels = before_pixels;
    after_pixels[lanes + 1][0] = 0;
    after_pixels[after_pixels.len - 1][3] = 128;
    const found = span(.{ .before = .{ .width = lanes + 1, .height = 2, .pixels = &before_pixels }, .after = .{ .width = lanes + 1, .height = 2, .pixels = &after_pixels } }, lanes + 1);
    try std.testing.expectEqual(@as(usize, 0), found.x);
    try std.testing.expectEqual(@as(usize, lanes + 1), found.width);
}

test {
    std.testing.refAllDecls(@This());
}
