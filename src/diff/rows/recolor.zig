//! Recognizes positional paint edits among repeated rows.

const std = @import("std");
const band = @import("band.zig");
const value = @import("../../value.zig");
const columns = @import("../columns.zig");
const pixel = @import("../pixel.zig");

/// A small positional replacement: its edit cost, the exclusive end of its
/// changed rows, and the most rows a replacement may span here.
pub const LocalEdit = struct { cost: usize, end: usize, replacement_rows: usize };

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

/// Reports whether paint across these columns is narrow: at most half the
/// width both images of the pair share.
pub fn narrowPaint(changed: value.ColumnRange, pair: value.Pair) bool {
    return changed.width <= @divFloor(pair.common().width, narrow_paint_width_divisor);
}

/// Keeps separate positional paint edits between stationary rows.
pub fn positionalPaintBands(before: band.Keys, after: band.Keys, first: usize, bounds: band.Bounds, bands: []band.Band) ?[]band.Band {
    const sample = bounds.sample;
    const max_rows = @max(paint_cluster_rows, bounds.replacement_rows);
    const sample_columns = sample.columns;
    var len: usize = 0;
    var run_first = first;
    var interrupted_ink = false;
    while (run_first < before.len) {
        var scan_end = run_first + 1;
        var stable: usize = 0;
        while (scan_end < before.len and stable < paint_anchor_rows) : (scan_end += 1) {
            stable = if (before[scan_end] == after[scan_end]) stable + 1 else 0;
            if (scan_end - stable - run_first >= max_rows) return null;
        }
        const run_end = scan_end - stable;
        if (run_end == before.len) return null;
        const changed = columns.spanRows(sample.pair, sample_columns, run_first, run_end);
        if (changed.width == 0 or !narrowPaint(changed, sample.pair)) return null;
        const before_flat = pixel.blankBand(sample.pair.before, run_first, run_end - run_first, changed);
        const after_flat = pixel.blankBand(sample.pair.after, run_first, run_end - run_first, changed);
        // Two distant overpaints can overlap vertically. In that case the
        // bounding rectangle includes paint and untouched space between them.
        if (!before_flat and !after_flat and !flatChanges(sample.pair, changed, run_first, run_end) and
            (changed.width > @divFloor(sample.pair.common().width, repeated_badge_width_divisor) or run_end - run_first > @divFloor(bounds.replacement_rows, repeated_badge_height_divisor) or
                !stationaryContour(sample.pair, changed, run_first, run_end))) return null;
        interrupted_ink = interrupted_ink or !(before_flat and after_flat);
        band.append(bands, &len, .{ .before = run_first, .after = run_first, .removed = run_end - run_first, .inserted = run_end - run_first });
        run_first = scan_end + (std.mem.indexOfDiff(u64, before[scan_end..], after[scan_end..]) orelse break);
    }
    return if (len > 1 and interrupted_ink) bands[0..len] else null;
}

/// Estimates the edit cost of a small positional replacement.
pub fn localEditCost(before: band.Keys, after: band.Keys, first: usize, bounds: band.Bounds) ?LocalEdit {
    if (first == 0) return null;
    const replacement_rows = if (bounds.narrow_edit) @max(narrow_paint_rows, bounds.replacement_rows) else bounds.replacement_rows;
    const end = band.changedEnd(before, after, first, before.len);
    if (end == before.len or end - first > replacement_rows) return null;
    var replaced: usize = 0;
    for (before[first..end], after[first..end]) |before_key, after_key| replaced += @intFromBool(before_key != after_key);
    // Separated edits are weaker evidence for one overpaint. In particular,
    // a short insertion can move a distant line while leaving the rows in
    // between equal at their original positions.
    if (paintDensity(replaced, end - first) == .lt) return null;
    if (!bounds.narrow_edit) {
        const sample = bounds.sample;
        if (!pixel.blankBand(sample.pair.before, first, end - first, sample.columns) and !pixel.blankBand(sample.pair.after, first, end - first, sample.columns)) return null;
    }
    return .{ .cost = 2 * replaced, .end = end, .replacement_rows = replacement_rows };
}

fn stationaryContour(pair: value.Pair, changed: value.ColumnRange, first: usize, end: usize) bool {
    const right = changed.end();
    if (changed.x == 0 or right >= pair.common().width) return false;
    for (first..end) |y| {
        const before_row = pair.before.row(y);
        const after_row = pair.after.row(y);
        const backdrop = before_row[changed.x - 1];
        if (!value.samePixel(backdrop, before_row[right]) or !value.samePixel(backdrop, after_row[changed.x - 1]) or
            !value.samePixel(backdrop, after_row[right])) return false;
        for (before_row[changed.x..right], after_row[changed.x..right]) |old, new| {
            if (value.samePixel(old, backdrop) != value.samePixel(new, backdrop)) return false;
        }
    }
    return true;
}

fn flatChanges(pair: value.Pair, changed: value.ColumnRange, first: usize, end: usize) bool {
    var colors: ?[2]value.Pixel = null;
    var before_flat = true;
    var after_flat = true;
    for (first..end) |y| {
        const before = pair.before.rowRun(y, changed);
        const after = pair.after.rowRun(y, changed);
        for (before, after) |old, new| {
            if (value.samePixel(old, new)) continue;
            if (colors == null) colors = .{ old, new };
            before_flat = before_flat and value.samePixel(old, colors.?[0]);
            after_flat = after_flat and value.samePixel(new, colors.?[1]);
            if (!before_flat and !after_flat) return false;
        }
    }
    return colors != null;
}

test {
    std.testing.refAllDecls(@This());
}
