//! Recognizes positional paint edits among repeated rows.

const std = @import("std");
const band = @import("band.zig");
const value = @import("../../value.zig");
const columns = @import("../columns.zig");
const pixel = @import("../pixel.zig");

// Narrow paint can extend beyond the length of a normal row replacement.
const narrow_paint_rows = 128;

// A row cluster can contain two separate overpaints with overlapping heights.
const paint_cluster_rows = 2 * narrow_paint_rows;

// Three quarters changed rows make one continuous overpaint.
const paint_density_numerator = 3;
const paint_density_denominator = 4;

// Separate local edits need an exact stationary run between their rows.
const paint_anchor_rows = 8;

const narrow_paint_width_divisor = 2;

// Repeated badges can match another row without moving its surrounding layout.
const repeated_badge_width_divisor = 4;

const repeated_badge_height_divisor = 2;

/// Orders the share of part in whole against the three quarters one
/// continuous overpaint needs. Assumes validated row or pixel counts, so the
/// products cannot overflow.
pub fn paintDensity(part: usize, whole: usize) std.math.Order {
    return std.math.order(paint_density_denominator * part, paint_density_numerator * whole);
}

/// Keeps separate positional paint edits between stationary rows.
pub fn positionalPaintBands(before: band.Keys, after: band.Keys, first: usize, bounds: band.Bounds, bands: []band.Band) ?[]band.Band {
    const sample = bounds.sample;
    const max_rows = @max(paint_cluster_rows, bounds.replacement_px);
    const sample_columns: pixel.ColumnRange = sample.columns;
    const max_width = sample.pair.common().width / narrow_paint_width_divisor;
    var len: usize = 0;
    var start = first;
    var interrupted_ink = false;
    while (start < before.len) {
        var end = start + 1;
        var stable: usize = 0;
        while (end < before.len and stable < paint_anchor_rows) : (end += 1) {
            stable = if (before[end] == after[end]) stable + 1 else 0;
            if (end - stable - start >= max_rows) return null;
        }
        const bottom = end - stable;
        if (bottom == before.len) return null;
        const changed = columns.spanRows(sample.pair, sample_columns, start, bottom);
        if (changed.width == 0 or changed.width > max_width) return null;
        const old_flat = columns.blankBand(sample.pair.before, start, bottom - start, changed);
        const new_flat = columns.blankBand(sample.pair.after, start, bottom - start, changed);
        // Two distant overpaints can overlap vertically. In that case the
        // bounding rectangle includes paint and untouched space between them.
        if (!old_flat and !new_flat and !flatChanges(sample.pair, changed, start, bottom) and
            (changed.width > sample.pair.common().width / repeated_badge_width_divisor or bottom - start > bounds.replacement_px / repeated_badge_height_divisor or
                !stationaryContour(sample.pair, changed, start, bottom))) return null;
        interrupted_ink = interrupted_ink or !(old_flat and new_flat);
        band.append(bands, &len, .{ .before = start, .after = start, .removed = bottom - start, .inserted = bottom - start });
        start = end + (std.mem.indexOfDiff(u64, before[end..], after[end..]) orelse break);
    }
    return if (len > 1 and interrupted_ink) bands[0..len] else null;
}

/// Estimates the edit cost of a small positional replacement.
pub fn localEditCost(before: band.Keys, after: band.Keys, first: usize, bounds: band.Bounds) ?struct { cost: usize, end: usize, limit: usize } {
    if (first == 0) return null;
    const limit = if (bounds.narrow_edit) @max(narrow_paint_rows, bounds.replacement_px) else bounds.replacement_px;
    const end = band.changedEnd(before, after, first, before.len);
    if (end == before.len or end - first > limit) return null;
    var replaced: usize = 0;
    for (before[first..end], after[first..end]) |old, new| replaced += @intFromBool(old != new);
    // Separated edits are weaker evidence for one overpaint. In particular,
    // a short insertion can move a distant line while leaving the rows in
    // between equal at their original positions.
    if (paintDensity(replaced, end - first) == .lt) return null;
    if (!bounds.narrow_edit) {
        const sample = bounds.sample;
        if (!columns.blankBand(sample.pair.before, first, end - first, sample.columns) and !columns.blankBand(sample.pair.after, first, end - first, sample.columns)) return null;
    }
    return .{ .cost = 2 * replaced, .end = end, .limit = limit };
}

fn stationaryContour(pair: value.Pair, changed: pixel.ColumnRange, top: usize, bottom: usize) bool {
    const right = changed.x + changed.width;
    if (changed.x == 0 or right >= pair.common().width) return false;
    for (top..bottom) |y| {
        const old = pair.before.row(y);
        const new = pair.after.row(y);
        const backdrop = old[changed.x - 1];
        if (!value.samePixel(backdrop, old[right]) or !value.samePixel(backdrop, new[changed.x - 1]) or
            !value.samePixel(backdrop, new[right])) return false;
        for (old[changed.x..right], new[changed.x..right]) |before, after| {
            if (value.samePixel(before, backdrop) != value.samePixel(after, backdrop)) return false;
        }
    }
    return true;
}

fn flatChanges(pair: value.Pair, changed: pixel.ColumnRange, top: usize, bottom: usize) bool {
    var colors: ?[2]value.Pixel = null;
    var old_flat = true;
    var new_flat = true;
    for (top..bottom) |y| {
        const before = changed.of(pair.before, y);
        const after = changed.of(pair.after, y);
        for (before, after) |old, new| {
            if (value.samePixel(old, new)) continue;
            if (colors == null) colors = .{ old, new };
            old_flat = old_flat and value.samePixel(old, colors.?[0]);
            new_flat = new_flat and value.samePixel(new, colors.?[1]);
            if (!old_flat and !new_flat) return false;
        }
    }
    return colors != null;
}

test {
    std.testing.refAllDecls(@This());
}
