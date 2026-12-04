//! Keeps text lines together without crossing a stationary divider.

const std = @import("std");
const device = @import("device.zig");
const value = @import("../../../value.zig");
const Box = value.Box;
const Region = value.Region;

const line_overlap = 0.7;

/// Maximum CSS height used when joining parts of a line.
pub const line_height = value.CssPx.init(48);

const line_gap_factor = 3;

const divider_context_rows = 3;

/// Reports whether two regions belong to one line of text.
pub fn sameLine(a: Region, b: Region, pair: value.Pair, max_height: f64) bool {
    const before_a = a.before orelse return false;
    const before_b = b.before orelse return false;
    const after_a = a.after orelse return false;
    const after_b = b.after orelse return false;
    if (!lineNeighbors(before_a, before_b, max_height) or !lineNeighbors(after_a, after_b, max_height)) return false;
    return !betweenDividers(pair, before_a, before_b, after_a, after_b);
}

fn betweenDividers(pair: value.Pair, before_a: Box, before_b: Box, after_a: Box, after_b: Box) bool {
    // Boxes come from the collector and are within each validated image.
    const first, const right = value.extentsIntersect(columnsBetween(before_a, before_b), columnsBetween(after_a, after_b)) orelse return false;
    const left = @max(1, first);
    if (left >= right) return false;
    // Collector boxes are whole pixels, so their union converts exactly.
    const lines_area = device.wholePixels(Box.unite(Box.unite(before_a, before_b), Box.unite(after_a, after_b)).?);
    const top = lines_area.y;
    const bottom = lines_area.bottom();
    const height = pair.common().height;
    if (top < divider_context_rows or bottom + divider_context_rows >= height) return false;
    const samples = [_]usize{ top - divider_context_rows, @divFloor(top + bottom, 2), bottom + divider_context_rows };
    for (left..right) |x| {
        const row = pair.before.row(samples[0]);
        const edge_left = row[x - 1];
        const edge_right = row[x];
        if (value.samePixel(edge_left, edge_right)) continue;
        for (samples) |y| {
            const before_row = pair.before.row(y);
            const after_row = pair.after.row(y);
            if (!value.samePixel(before_row[x - 1], edge_left) or !value.samePixel(after_row[x - 1], edge_left) or
                !value.samePixel(before_row[x], edge_right) or !value.samePixel(after_row[x], edge_right)) break;
        } else return true;
    }
    return false;
}

/// The columns between two boxes on one line, as a first index and an
/// exclusive end; the first is at or past the end when they touch or overlap.
fn columnsBetween(a: Box, b: Box) [2]usize {
    return .{ device.index(@min(a.right(), b.right())), device.index(@max(a.x, b.x)) };
}

fn lineNeighbors(a: Box, b: Box, max_height: f64) bool {
    const tallest = @max(a.height, b.height);
    const overlap = value.overlapAlong(.row, a, b);
    const gap_px = -value.overlapAlong(.column, a, b);
    return tallest <= max_height and overlap >= line_overlap * @min(a.height, b.height) and gap_px <= line_gap_factor * tallest;
}

test {
    std.testing.refAllDecls(@This());
}
