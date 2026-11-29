//! Routes badge leaders around existing marks and screenshot ink.

const std = @import("std");
const drawing = @import("../drawing.zig");
const value = @import("../../value.zig");
const placement = @import("placement.zig");
const geometry = @import("../geometry.zig");
const canvas = drawing.canvas;
const palette = drawing.palette;
const SheetRect = value.SheetRect;
const roundSpan = canvas.roundSpan;
const Badge = @import("../detail.zig").Badge;
const white = palette.white;
const Pixel = value.Pixel;
const Image = value.Image;
const Crop = geometry.Crop;

/// Sheet-space endpoints of the visible connection to a mark.
pub const Leader = struct {
    first_y: usize,
    last_y: usize,
    top_x: usize,
    bottom_x: usize,

    /// Finds the badge and mark endpoints.
    pub fn init(mark: SheetRect, badge_box: SheetRect) Leader {
        const a_x = badge_box.x + badge_box.width / 2;
        const a_y = badge_box.y + badge_box.height / 2;
        const b_x = std.math.clamp(a_x, mark.x, mark.right() - 1);
        const b_y = std.math.clamp(a_y, mark.y, mark.bottom() - 1);
        return .{
            .first_y = @min(a_y, b_y),
            .last_y = @max(a_y, b_y),
            .top_x = if (a_y < b_y) a_x else b_x,
            .bottom_x = if (a_y < b_y) b_x else a_x,
        };
    }

    /// Returns the leader stroke on a sheet row outside the marked pixels.
    pub fn span(self: Leader, mark: SheetRect, y: usize) ?[2]usize {
        if (y < self.first_y or y > self.last_y) return null;
        const dx = @max(self.top_x, self.bottom_x) - @min(self.top_x, self.bottom_x);
        const dy = self.last_y - self.first_y;
        const start = if (dy == 0) 0 else (y - self.first_y) * dx / dy;
        const end = if (dy == 0) dx else (@min(self.last_y, y + 1) - self.first_y) * dx / dy;
        var left = if (self.top_x <= self.bottom_x) self.top_x + start else self.top_x - end;
        var right = 1 + if (self.top_x <= self.bottom_x) self.top_x + end else self.top_x - start;
        if (mark.containsRow(y)) {
            // A span reaches the mark from only one side.
            if (left < mark.x) right = @min(right, mark.x) else left = @max(left, mark.right());
        }
        return if (left < right) .{ left, right } else null;
    }
};

const LeaderClearance = enum { clear, ink, obstructed };

// Stop looking for flat paint on very long paths over scaled captures.
const max_leader_samples = 64 * 1024;

const diagonal_clearance_px = 32;

/// Chooses a badge position and checks whether its leader crosses ink.
pub fn routeBadge(mark: SheetRect, outside: ?SheetRect, image: Image, crop: Crop, diameter: usize, obstacles: []const SheetRect) Badge {
    if (outside) |position| {
        const aligned = (position.x < mark.right() and mark.x < position.right()) or
            (position.y < mark.bottom() and mark.y < position.bottom());
        const pane = crop.target;
        const inset = @min(mark.x - pane.x, mark.y - pane.y, pane.right() - mark.right(), pane.bottom() - mark.bottom());
        const near_edge = inset <= diameter / 4;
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
    for (around, 0..) |bounds, side| {
        const initial = placement.place(mark, bounds, diameter, obstacles) orelse continue;
        const radius = diameter / 2;
        const across_rows = side % 2 != 0;
        const start = if (across_rows) bounds.y else bounds.x;
        const finish = (if (across_rows) bounds.bottom() else bounds.right()) - diameter;
        const center = if (across_rows) mark.y + mark.height / 2 else mark.x + mark.width / 2;
        const at = std.math.clamp(center -| radius, start, finish);
        const first = if (across_rows) mark.y else mark.x;
        const last = if (across_rows) mark.bottom() else mark.right();
        const placed = if (across_rows) initial.y else initial.x;
        for ([_]usize{ at, @max(start, at -| radius), @min(finish, at + radius), placed }) |along| {
            if (along >= last or along + diameter <= first) continue;
            var candidate = initial;
            if (across_rows) candidate.y = along else candidate.x = along;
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
        const span = roundSpan(badge_box, badge_box.width / 2, y) orelse continue;
        const row: SheetRect = .{ .x = span[0], .y = y, .width = span[1] - span[0], .height = 1 };
        if (paintClearance(image, crop, row, &remaining, &background) != .clear) return false;
    }
    return true;
}

fn leaderClearance(mark: SheetRect, badge_box: SheetRect, image: Image, crop: Crop, obstacles: []const SheetRect) LeaderClearance {
    const leader = Leader.init(mark, badge_box);
    var remaining: usize = max_leader_samples;
    var background: ?Pixel = null;
    var obstructed = false;
    // A diagonal needs room beside it to stay visually clear of other rows.
    const padding: usize = if (leader.top_x != leader.bottom_x and leader.first_y != leader.last_y) diagonal_clearance_px else 0;
    for (leader.first_y..leader.last_y + 1) |y| {
        const span = leader.span(mark, y) orelse continue;
        const line: SheetRect = .{ .x = span[0], .y = y, .width = span[1] - span[0], .height = 1 };
        obstructed = obstructed or overlapsAny(line, obstacles);
        if (!line.overlaps(crop.target)) continue;
        var start = span[0] -| padding;
        var end = span[1] + padding;
        if (mark.containsRow(y)) {
            if (span[0] < mark.x) end = @min(end, mark.x) else start = @max(start, mark.right());
        }
        const top = @max(y -| padding, crop.target.y);
        const bottom = @min(y + padding + 1, crop.target.bottom());
        const guard: SheetRect = .{ .x = start, .y = top, .width = end - start, .height = bottom - top };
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
    const x0 = crop.source.x + left * crop.source.width / crop.target.width;
    const x1 = crop.source.x + (right * crop.source.width + crop.target.width - 1) / crop.target.width;
    const y0 = crop.source.y + top * crop.source.height / crop.target.height;
    const y1 = crop.source.y + (bottom * crop.source.height + crop.target.height - 1) / crop.target.height;
    const count = (x1 - x0) * (y1 - y0);
    if (count > remaining.*) return .obstructed;
    remaining.* -= count;
    for (y0..y1) |source_y| {
        const pixels = image.row(source_y)[x0..x1];
        const paint = background.* orelse pixels[0];
        for (pixels) |pixel| if (!value.samePixel(pixel, paint)) return .ink;
        background.* = paint;
    }
    return .clear;
}

test "overview leaders move a blocked badge near the edited box" {
    const width = 320;
    const height = 200;
    var pixels: [width * height]Pixel = @splat(white);
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const crop: Crop = .{
        .source = .{ .x = 0, .y = 0, .width = width, .height = height },
        .target = .{ .x = 60, .y = 0, .width = width, .height = height },
    };
    const mark: SheetRect = .{ .x = 330, .y = 70, .width = 20, .height = 20 };
    const aligned: SheetRect = .{ .x = 0, .y = 60, .width = 40, .height = 40 };
    const diagonal: SheetRect = .{ .x = 0, .y = 39, .width = 40, .height = 40 };
    try std.testing.expect(routeBadge(mark, aligned, image, crop, 40, &.{}) == .linked);
    for (78..83) |y| @memset(pixels[y * width + 20 ..][0..15], palette.ink);
    for (60..69) |y| @memset(pixels[y * width + 95 ..][0..18], palette.ink);
    for ([_]SheetRect{ aligned, diagonal }) |outside| {
        const route = routeBadge(mark, outside, image, crop, 40, &.{});
        try std.testing.expect(route != .linked);
        try std.testing.expect(!std.meta.eql(route.position().?, outside));
        try std.testing.expect(route.position().?.distanceSquared(mark) <= 40 * 40);
    }
}

test "an in-pane badge avoids text directly above the edited box" {
    const width = 240;
    const height = 180;
    var pixels: [width * height]Pixel = @splat(white);
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const crop: Crop = .{
        .source = .{ .x = 0, .y = 0, .width = width, .height = height },
        .target = .{ .x = 0, .y = 0, .width = width, .height = height },
    };
    const mark: SheetRect = .{ .x = 20, .y = 104, .width = 80, .height = 30 };
    for (90..100) |y| @memset(pixels[y * width + 22 ..][0..84], palette.ink);
    for (140..180) |y| @memset(pixels[y * width + 20 ..][0..82], palette.ink);
    const diameter = 40;
    const diagonal: SheetRect = .{ .x = width, .y = 54, .width = diameter, .height = diameter };
    for ([_]?SheetRect{ null, diagonal }) |outside| {
        const badge = routeBadge(mark, outside, image, crop, diameter, &.{});
        try std.testing.expect(badge == .plain);
        try std.testing.expect(badge.plain.x >= mark.right());
        try std.testing.expectEqual(mark.y + mark.height / 2, badge.plain.y + diameter / 2);
        try std.testing.expect(badgeOnPaint(image, crop, badge.plain));
    }
}

test {
    std.testing.refAllDecls(@This());
}
