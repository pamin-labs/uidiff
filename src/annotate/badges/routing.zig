//! Routes badge leaders around existing marks and screenshot ink.

const std = @import("std");
const drawing = @import("../drawing.zig");
const value = @import("../../value.zig");
const placement = @import("placement.zig");
const geometry = @import("../geometry.zig");
const canvas = drawing.canvas;
const palette = drawing.palette;
const SheetRect = value.SheetRect;
const roundedColumns = canvas.roundedColumns;
const Badge = @import("../detail.zig").Badge;
const Pixel = value.Pixel;
const Image = value.Image;
const Crop = geometry.Crop;
const Axis = value.Axis;

/// Sheet-space endpoints of the visible connection to a mark: the upper one
/// at (upper_x, upper_y), the lower at (lower_x, lower_y).
pub const Leader = struct {
    upper_y: usize,
    lower_y: usize,
    upper_x: usize,
    lower_x: usize,

    /// Finds the badge and mark endpoints.
    pub fn init(mark: SheetRect, badge_box: SheetRect) Leader {
        const badge_x = badge_box.x + @divFloor(badge_box.width, 2);
        const badge_y = badge_box.y + @divFloor(badge_box.height, 2);
        const mark_x = std.math.clamp(badge_x, mark.x, mark.right() - 1);
        const mark_y = std.math.clamp(badge_y, mark.y, mark.bottom() - 1);
        return .{
            .upper_y = @min(badge_y, mark_y),
            .lower_y = @max(badge_y, mark_y),
            .upper_x = if (badge_y < mark_y) badge_x else mark_x,
            .lower_x = if (badge_y < mark_y) mark_x else badge_x,
        };
    }

    /// Returns the leader's columns on a sheet row outside the marked pixels.
    pub fn columns(self: Leader, mark: SheetRect, y: usize) ?value.SheetColumnRange {
        if (y < self.upper_y or y > self.lower_y) return null;
        const dx = @max(self.upper_x, self.lower_x) - @min(self.upper_x, self.lower_x);
        const dy = self.lower_y - self.upper_y;
        const first = if (dy == 0) 0 else @divFloor((y - self.upper_y) * dx, dy);
        const end = if (dy == 0) dx else @divFloor((@min(self.lower_y, y + 1) - self.upper_y) * dx, dy);
        var left = if (self.upper_x <= self.lower_x) self.upper_x + first else self.upper_x - end;
        var right = 1 + if (self.upper_x <= self.lower_x) self.upper_x + end else self.upper_x - first;
        if (mark.containsRow(y)) {
            // The leader reaches the mark from only one side.
            if (left < mark.x) right = @min(right, mark.x) else left = @max(left, mark.right());
        }
        return if (left < right) .{ .x = left, .width = right - left } else null;
    }
};

const LeaderClearance = enum { clear, ink, obstructed };

// Stop looking for flat paint on very long paths over scaled captures.
const max_leader_samples = 64 * 1024;

const diagonal_clearance = 32;

/// Chooses a badge position and checks whether its leader crosses ink.
pub fn routeBadge(mark: SheetRect, outside: ?SheetRect, image: Image, crop: Crop, diameter: usize, obstacles: []const SheetRect) Badge {
    if (outside) |position| {
        const aligned = (position.x < mark.right() and mark.x < position.right()) or
            (position.y < mark.bottom() and mark.y < position.bottom());
        const pane = crop.target;
        const inset = @min(mark.x - pane.x, mark.y - pane.y, pane.right() - mark.right(), pane.bottom() - mark.bottom());
        const near_edge = inset <= @divFloor(diameter, 4);
        if ((aligned or near_edge) and position.distanceSquared(mark) <= diameter * diameter) return .{ .plain = position };
        const clearance = leaderClearance(mark, position, image, crop, obstacles);
        if (clearance == .clear and (aligned or near_edge)) return .{ .linked = position };
        if (adjacentOnPaint(mark, image, crop, diameter, obstacles)) |adjacent| return .{ .plain = adjacent };
        return if (clearance == .clear) .{ .linked = position } else .{ .plain = position };
    }
    return if (adjacentOnPaint(mark, image, crop, diameter, obstacles)) |position| .{ .plain = position } else .none;
}

fn adjacentOnPaint(mark: SheetRect, image: Image, crop: Crop, diameter: usize, obstacles: []const SheetRect) ?SheetRect {
    const pane = crop.target;
    const around = [_]SheetRect{
        .{ .x = pane.x, .y = pane.y, .width = pane.width, .height = mark.y - pane.y },
        .{ .x = pane.x, .y = pane.y, .width = mark.x - pane.x, .height = pane.height },
        .{ .x = pane.x, .y = mark.bottom(), .width = pane.width, .height = pane.bottom() - mark.bottom() },
        .{ .x = mark.right(), .y = pane.y, .width = pane.right() - mark.right(), .height = pane.height },
    };
    var best: ?SheetRect = null;
    var distance: usize = std.math.maxInt(usize);
    // Above, left, below, right, as placement probes: a badge above or below
    // the mark slides across columns.
    for (around, [_]Axis{ .column, .row, .column, .row }) |bounds, axis| {
        const initial = placement.place(mark, bounds, diameter, obstacles) orelse continue;
        // The probes step half a badge from the centered start and stay in
        // the lane centeredAlong clamps to.
        const radius = @divFloor(diameter, 2);
        const low, const bounds_end = axis.extent(bounds);
        const high = bounds_end - diameter;
        const first, const end = axis.extent(mark);
        const at = placement.centeredAlong(axis, mark, bounds, diameter);
        const placed = axis.extent(initial)[0];
        for ([_]usize{ at, @max(low, at -| radius), @min(high, at + radius), placed }) |along| {
            if (along >= end or along + diameter <= first) continue;
            var candidate = initial;
            switch (axis) {
                .column => candidate.x = along,
                .row => candidate.y = along,
            }
            const gap = candidate.distanceSquared(mark);
            if (gap >= distance or gap > diameter * diameter) continue;
            if (overlapsAny(candidate, obstacles) or !badgeOnPaint(image, crop, candidate)) continue;
            best = candidate;
            distance = gap;
        }
    }
    return best;
}

fn overlapsAny(rect: SheetRect, obstacles: []const SheetRect) bool {
    for (obstacles) |obstacle| if (rect.overlaps(obstacle)) return true;
    return false;
}

fn badgeOnPaint(image: Image, crop: Crop, badge_box: SheetRect) bool {
    var remaining: usize = max_leader_samples;
    var background: ?Pixel = null;
    for (badge_box.y..badge_box.bottom()) |y| {
        const columns = roundedColumns(badge_box, @divFloor(badge_box.width, 2), y) orelse continue;
        const row_rect: SheetRect = .{ .x = columns.x, .y = y, .width = columns.width, .height = 1 };
        if (paintClearance(image, crop, row_rect, &remaining, &background) != .clear) return false;
    }
    return true;
}

fn leaderClearance(mark: SheetRect, badge_box: SheetRect, image: Image, crop: Crop, obstacles: []const SheetRect) LeaderClearance {
    const leader = Leader.init(mark, badge_box);
    var remaining: usize = max_leader_samples;
    var background: ?Pixel = null;
    var obstructed = false;
    // A diagonal needs room beside it to stay visually clear of other rows.
    const padding: usize = if (leader.upper_x != leader.lower_x and leader.upper_y != leader.lower_y) diagonal_clearance else 0;
    for (leader.upper_y..leader.lower_y + 1) |y| {
        const columns = leader.columns(mark, y) orelse continue;
        const row_rect: SheetRect = .{ .x = columns.x, .y = y, .width = columns.width, .height = 1 };
        obstructed = obstructed or overlapsAny(row_rect, obstacles);
        if (!row_rect.overlaps(crop.target)) continue;
        var first = columns.x -| padding;
        var end = columns.end() + padding;
        if (mark.containsRow(y)) {
            if (columns.x < mark.x) end = @min(end, mark.x) else first = @max(first, mark.right());
        }
        const top = @max(y -| padding, crop.target.y);
        const bottom = @min(y + padding + 1, crop.target.bottom());
        const guard: SheetRect = .{ .x = first, .y = top, .width = end - first, .height = bottom - top };
        const clearance = paintClearance(image, crop, guard, &remaining, &background);
        if (clearance != .clear) return clearance;
    }
    return if (obstructed) .obstructed else .clear;
}

fn paintClearance(image: Image, crop: Crop, area: SheetRect, remaining: *usize, background: *?Pixel) LeaderClearance {
    if (area.width == 0 or area.height == 0 or !area.overlaps(crop.target)) return .clear;
    const left = @max(area.x, crop.target.x) - crop.target.x;
    const right = @min(area.right(), crop.target.right()) - crop.target.x;
    const top = @max(area.y, crop.target.y) - crop.target.y;
    const bottom = @min(area.bottom(), crop.target.bottom()) - crop.target.y;
    // A crop's target is at least one pixel each way: a pane's preview size
    // (PaneLayout.preview) and a zoomed crop (Zoom.apply) keep each side at
    // least 1.
    const first_x = crop.sourceAt(.column, left);
    const end_x = crop.sourceEnd(.column, right);
    const first_y = crop.sourceAt(.row, top);
    const end_y = crop.sourceEnd(.row, bottom);
    const count = (end_x - first_x) * (end_y - first_y);
    if (count > remaining.*) return .obstructed;
    remaining.* -= count;
    for (first_y..end_y) |source_y| {
        const pixels = image.row(source_y)[first_x..end_x];
        const paint = background.* orelse pixels[0];
        for (pixels) |pixel| if (!value.samePixel(pixel, paint)) return .ink;
        background.* = paint;
    }
    return .clear;
}

test "overview leaders move a blocked badge near the edited box" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    const width = 320;
    const height = 200;
    var page = try painters.Canvas.init(width, height);
    defer page.deinit();
    const image = page.view;
    const crop: Crop = .{
        .source = geometry.wholeImage(image.size()),
        .target = .{ .x = 60, .y = 0, .width = width, .height = height },
    };
    const mark: SheetRect = .{ .x = 330, .y = 70, .width = 20, .height = 20 };
    const aligned: SheetRect = .{ .x = 0, .y = 60, .width = 40, .height = 40 };
    const diagonal: SheetRect = .{ .x = 0, .y = 39, .width = 40, .height = 40 };
    try std.testing.expect(routeBadge(mark, aligned, image, crop, 40, &.{}) == .linked);
    page.fill(20, 78, 15, 5, palette.ink);
    page.fill(95, 60, 18, 9, palette.ink);
    for ([_]SheetRect{ aligned, diagonal }) |outside| {
        const route = routeBadge(mark, outside, image, crop, 40, &.{});
        try std.testing.expect(route != .linked);
        try std.testing.expect(!std.meta.eql(route.position().?, outside));
        try std.testing.expect(route.position().?.distanceSquared(mark) <= 40 * 40);
    }
}

test "an in-pane badge avoids text directly above the edited box" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    const width = 240;
    const height = 180;
    var page = try painters.Canvas.init(width, height);
    defer page.deinit();
    const image = page.view;
    const crop: Crop = .{
        .source = geometry.wholeImage(image.size()),
        .target = .{ .x = 0, .y = 0, .width = width, .height = height },
    };
    const mark: SheetRect = .{ .x = 20, .y = 104, .width = 80, .height = 30 };
    page.fill(22, 90, 84, 10, palette.ink);
    page.fill(20, 140, 82, 40, palette.ink);
    const diameter = 40;
    const diagonal: SheetRect = .{ .x = width, .y = 54, .width = diameter, .height = diameter };
    for ([_]?SheetRect{ null, diagonal }) |outside| {
        const badge = routeBadge(mark, outside, image, crop, diameter, &.{});
        try std.testing.expect(badge == .plain);
        try std.testing.expect(badge.plain.x >= mark.right());
        try std.testing.expectEqual(mark.y + @divFloor(mark.height, 2), badge.plain.y + @divFloor(diameter, 2));
        try std.testing.expect(badgeOnPaint(image, crop, badge.plain));
    }
}

test {
    std.testing.refAllDecls(@This());
}
