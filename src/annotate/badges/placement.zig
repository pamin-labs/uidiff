//! Finds room for annotation badges around overview and detail marks.
const std = @import("std");
const value = @import("../../value.zig");
const SheetRect = value.SheetRect;
const Axis = value.Axis;

const Search = struct { result: ?SheetRect = null, distance: usize };
const gap = 6;

/// Finds a badge position near its mark within the supplied bounds.
pub fn place(mark: SheetRect, bounds: SheetRect, diameter: usize, obstacles: []const SheetRect) ?SheetRect {
    const reach = 2 * diameter + gap;
    return placeWithin(mark, bounds, diameter, obstacles, reach * reach);
}

/// Finds an outside spot at any distance, still preferring a nearby badge.
pub fn placeOutside(mark: SheetRect, bounds: SheetRect, diameter: usize, obstacles: []const SheetRect) ?SheetRect {
    return placeWithin(mark, bounds, diameter, obstacles, std.math.maxInt(usize));
}

/// Returns the first coordinate along the axis of a badge centered on the
/// mark, clamped to the lane, which must be at least diameter long there.
pub fn centeredAlong(axis: Axis, mark: SheetRect, lane: SheetRect, diameter: usize) usize {
    const low, const lane_end = axis.extent(lane);
    const first, const end = axis.extent(mark);
    return std.math.clamp((first + @divFloor(end - first, 2)) -| @divFloor(diameter, 2), low, lane_end - diameter);
}

/// Reports whether rect overlaps any of the obstacles. Inline: measured
/// smaller inlined into the badge search; see PR #119.
pub inline fn overlapsAny(rect: SheetRect, obstacles: []const SheetRect) bool {
    for (obstacles) |obstacle| if (rect.overlaps(obstacle)) return true;
    return false;
}

fn placeWithin(mark: SheetRect, bounds: SheetRect, diameter: usize, obstacles: []const SheetRect, limit: usize) ?SheetRect {
    if (bounds.width < diameter or bounds.height < diameter) return null;
    // Sheet coordinates come from bounded previews and from rows that
    // geometry.sheetAdd keeps within value.max_extent, far below
    // maxInt(isize), so these casts and the signed sums below cannot overflow.
    const d: isize = @intCast(diameter);
    const max_x: isize = @intCast(bounds.right() - diameter);
    const max_y: isize = @intCast(bounds.bottom() - diameter);
    const low_x: isize = @intCast(bounds.x);
    const low_y: isize = @intCast(bounds.y);
    const x: isize = @intCast(mark.x);
    const y: isize = @intCast(mark.y);
    const right: isize = @intCast(mark.right());
    const bottom: isize = @intCast(mark.bottom());
    const xs = [_]isize{ x, right - d, @intCast(centeredAlong(.column, mark, bounds, diameter)) };
    const ys = [_]isize{ y, bottom - d, @intCast(centeredAlong(.row, mark, bounds, diameter)) };
    const sides_x = [_]isize{ x - d - gap, right + gap };
    const sides_y = [_]isize{ y - d - gap, bottom + gap };
    var best: Search = .{ .distance = limit };

    for ([_]bool{ false, true }) |clamp_edges| {
        // Above, left, below, right: a probe above or below the mark moves
        // across columns.
        for ([_]Axis{ .column, .row, .column, .row }, 0..) |axis, side| {
            const low, const high, const cross_low, const cross_high, const edge, const points = switch (axis) {
                .column => .{ low_x, max_x, low_y, max_y, sides_y[@divFloor(side, 2)], xs },
                .row => .{ low_y, max_y, low_x, max_x, sides_x[@divFloor(side, 2)], ys },
            };
            const at = if (clamp_edges) std.math.clamp(edge, cross_low, cross_high) else edge;
            for (points) |point| {
                const along = std.math.clamp(point, low, high);
                considerAcross(mark, bounds, diameter, axis, along, at, obstacles, &best);
            }
            for (obstacles) |obstacle| {
                const first, const end = extent(obstacle, axis);
                considerAcross(mark, bounds, diameter, axis, first - d - gap, at, obstacles, &best);
                considerAcross(mark, bounds, diameter, axis, end + gap, at, obstacles, &best);
            }
        }
        if (best.result != null) return best.result;
    }
    // Crowded marks may only have room diagonally.
    const edges = 2 + 2 * obstacles.len;
    for (0..edges) |i| {
        const near_x = axisEdge(obstacles, i, low_x, max_x, d, .column);
        for (0..edges) |j| {
            const near_y = axisEdge(obstacles, j, low_y, max_y, d, .row);
            consider(mark, bounds, diameter, near_x, near_y, obstacles, &best);
        }
    }
    return best.result;
}

fn axisEdge(obstacles: []const SheetRect, i: usize, min: isize, max: isize, diameter: isize, axis: Axis) isize {
    if (i < 2) return if (i == 0) min else max;
    const first, const end = extent(obstacles[@divFloor(i - 2, 2)], axis);
    return std.math.clamp(if (i % 2 == 0) first - diameter else end, min, max);
}

fn considerAcross(mark: SheetRect, bounds: SheetRect, diameter: usize, axis: Axis, along: isize, at: isize, obstacles: []const SheetRect, best: *Search) void {
    const x, const y = switch (axis) {
        .column => .{ along, at },
        .row => .{ at, along },
    };
    consider(mark, bounds, diameter, x, y, obstacles, best);
}

// A rectangle's extent along an axis, signed for probes past its edges. The
// casts hold for sheet coordinates, as placeWithin's comment says.
fn extent(rect: SheetRect, axis: Axis) [2]isize {
    const first, const end = axis.extent(rect);
    return .{ @intCast(first), @intCast(end) };
}

fn consider(mark: SheetRect, bounds: SheetRect, diameter: usize, x: isize, y: isize, obstacles: []const SheetRect, best: *Search) void {
    const left = std.math.cast(usize, x) orelse return;
    const top = std.math.cast(usize, y) orelse return;
    if (left < bounds.x or top < bounds.y or left + diameter > bounds.right() or top + diameter > bounds.bottom()) return;
    const candidate: SheetRect = .{ .x = left, .y = top, .width = diameter, .height = diameter };
    const distance = candidate.distanceSquared(mark);
    if (distance >= best.distance or candidate.overlaps(mark)) return;
    if (overlapsAny(candidate, obstacles)) return;
    best.* = .{ .result = candidate, .distance = distance };
}

test "blocked badge ties preserve top, left, bottom and right probe order" {
    const mark: SheetRect = .{ .x = 10, .y = 10, .width = 6, .height = 6 };
    const bounds: SheetRect = .{ .x = 0, .y = 0, .width = 30, .height = 30 };
    const diameter = 4;
    const expected = [_]SheetRect{
        .{ .x = 10, .y = 0, .width = diameter, .height = diameter },
        .{ .x = 0, .y = 10, .width = diameter, .height = diameter },
        .{ .x = 10, .y = 22, .width = diameter, .height = diameter },
        .{ .x = 22, .y = 10, .width = diameter, .height = diameter },
    };
    const blocked = [_]SheetRect{
        .{ .x = 0, .y = 0, .width = bounds.width, .height = diameter },
        .{ .x = 0, .y = 0, .width = diameter, .height = bounds.height },
        .{ .x = 0, .y = 22, .width = bounds.width, .height = bounds.height - 22 },
    };
    for (expected, 0..) |spot, n| {
        try std.testing.expectEqual(@as(?SheetRect, spot), place(mark, bounds, diameter, blocked[0..n]));
    }
}

test "centered probe rounds as centeredAlong for an even-width mark" {
    const mark: SheetRect = .{ .x = 10, .y = 20, .width = 10, .height = 4 };
    const bounds: SheetRect = .{ .x = 0, .y = 0, .width = 40, .height = 40 };
    const diameter = 5;
    // Block the probes level with the mark's edges above it, so only the
    // centered one is free there.
    const blocked = [_]SheetRect{
        .{ .x = 10, .y = 0, .width = 1, .height = 15 },
        .{ .x = 19, .y = 0, .width = 1, .height = 15 },
    };
    const x = centeredAlong(.column, mark, bounds, diameter);
    try std.testing.expectEqual(13, x);
    try std.testing.expectEqual(@as(?SheetRect, .{ .x = x, .y = 9, .width = diameter, .height = diameter }), place(mark, bounds, diameter, &blocked));
}

test {
    std.testing.refAllDecls(@This());
}
