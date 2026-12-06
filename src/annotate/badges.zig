//! Plans badge placement and exposes the drawing of badges on sheet rows.

const std = @import("std");
const drawing = @import("drawing.zig");
const routing = @import("badges/routing.zig");
const draw = @import("badges/draw.zig");
const value = @import("../value.zig");
const placement = @import("badges/placement.zig");
const geometry = @import("geometry.zig");
const text = drawing.text;
const detail = @import("detail.zig");
const SheetRect = value.SheetRect;
const PaneLayout = geometry.PaneLayout;
const BaseUnit = geometry.BaseUnit;
const textWidth = text.textWidth;
const Detail = detail.Detail;
const Focus = detail.Focus;
const focus_slot_width = geometry.focus_slot_width;
const Allocator = std.mem.Allocator;
const Image = value.Image;
const Region = value.Region;

/// Draws one sheet row of a mark's halo and its badge, with the leader its route allows.
pub const drawMark = draw.drawMark;
/// Draws one sheet row of a mark's frame, tinted by its kind, inside a white halo.
pub const drawFrame = draw.drawFrame;
/// Sheet rows a mark's frame and halo reach past its rectangle on each side.
pub const mark_overhang = draw.mark_overhang;
/// Draws one sheet row of a badge: a white ring around a disc tinted by kind, and its number.
pub const drawBadge = draw.drawBadge;

/// Whether the gutter carries an alignment ribbon.
pub const Gutter = enum { plain, ribbons };

/// The sheet layout overview badges are placed in.
const OverviewLayout = struct {
    panes: geometry.SideRects,
    size: value.Size,
    captions: geometry.SideRects,
    gutter: Gutter,
    pane_layout: PaneLayout,
};

const badge_radius: BaseUnit = .init(26);

/// Inner radius of a badge over a panoramic sheet's panes.
const overview_badge_radius: BaseUnit = .init(18);

// Keeps overview badges away from the pane and sheet edges on thin sheets.
const thin_badge_gap: BaseUnit = .init(8);

// Inline space around a focus caption when reserving its badge obstacle.
const caption_padding = 12;

/// Returns the outside diameter of a detail badge in sheet pixels.
pub fn badgeDiameter(pane_layout: PaneLayout) usize {
    return outerDiameter(badge_radius, pane_layout);
}

/// Returns the outside diameter of a badge over the main panes.
pub fn overviewDiameter(pane_layout: PaneLayout) usize {
    return outerDiameter(if (pane_layout.arrangement == .panoramic) overview_badge_radius else badge_radius, pane_layout);
}

/// Returns how many rows past a pane's top or bottom an overview badge may
/// sit: its lane above the pane is one overview badge tall.
pub fn overviewReach(pane_layout: PaneLayout) usize {
    return overviewDiameter(pane_layout);
}

/// Returns how many rows above a focus crop its header badge lane reaches.
pub fn focusHeaderReach(pane_layout: PaneLayout) usize {
    return badgeDiameter(pane_layout);
}

/// Moves the panes and widens the sheet so an overview badge beside a
/// pane's edge has an outside lane wide enough for it and its clearance.
pub fn reserveLanes(panes: *geometry.SideRects, size: *value.Size, pane_layout: PaneLayout, pair: value.Pair, regions: []const Region) void {
    const diameter = overviewDiameter(pane_layout);
    // A lane holds the badge and keeps its clearance on both sides.
    const needed = diameter + 2 * thinPaneClearance(panes.*, pane_layout);
    var left = false;
    var right = false;
    var middle = false;
    for (regions) |region| {
        for (panes.values, std.enums.values(value.Side)) |pane, side| {
            const image = pair.get(side);
            const box = region.boxOn(side);
            const mark = geometry.offsetMark(geometry.sourceRect(box), pane, image.size()) orelse continue;
            const near_left = mark.x - pane.x < diameter;
            const near_right = pane.right() - mark.right() < diameter;
            const gutter_flank = gutterFlank(pane_layout.arrangement, side);
            left = left or (near_left and gutter_flank != .left);
            right = right or (near_right and gutter_flank != .right);
            middle = middle or (near_left and gutter_flank == .left) or (near_right and gutter_flank == .right);
        }
    }
    if (left) {
        const extra = needed -| panes.get(.before).x;
        panes.getPtr(.before).x += extra;
        panes.getPtr(.after).x += extra;
        size.width += extra;
    }
    if (middle) {
        const extra = needed -| geometry.gutterWidth(panes.*);
        panes.getPtr(.after).x += extra;
        size.width += extra;
    }
    if (right) size.width = @max(size.width, geometry.panesRight(panes.*) + needed);
}

/// Assigns non-overlapping overview and focus badge positions.
pub fn placeBadges(allocator: Allocator, details: []Detail, focuses: []const Focus, pair: value.Pair, layout: *const OverviewLayout) Allocator.Error!void {
    if (details.len == 0) return;
    const storage = try allocator.alloc(SheetRect, 4 * details.len + layout.panes.values.len);
    defer allocator.free(storage);
    placeOverview(details, storage, pair, layout);
    // Scaled once here rather than per side in placeFocus: measured smaller;
    // see PR #122.
    const caption_size = layout.pane_layout.toSheet(geometry.caption_size);
    for (focuses, 0..) |*focus, group| {
        for (std.enums.values(value.Side)) |side| placeFocus(details, storage, pair.get(side), focus, side, group, caption_size, layout.pane_layout);
    }
}

fn placeOverview(details: []Detail, storage: []SheetRect, pair: value.Pair, layout: *const OverviewLayout) void {
    const diameter = overviewDiameter(layout.pane_layout);
    const reach = overviewReach(layout.pane_layout);
    const clearance = thinPaneClearance(layout.panes, layout.pane_layout);
    var placed: std.ArrayList(SheetRect) = .initBuffer(storage);
    for (layout.captions.values) |caption| placed.appendAssumeCapacity(caption);
    for (details) |region_detail| {
        for (region_detail.marks.values) |maybe| if (maybe) |mark| placed.appendAssumeCapacity(mark);
    }
    for (layout.panes.values, std.enums.values(value.Side)) |pane, side| {
        const image = pair.get(side);
        const crop = geometry.paneCrop(image.size(), pane);
        const gutter_flank = gutterFlank(layout.pane_layout.arrangement, side);
        const left_edge = @min(pane.x, clearance + if (gutter_flank == .left) layout.panes.get(.before).right() else 0);
        const right_edge = @max(pane.right(), (if (gutter_flank == .right) layout.panes.get(.after).x else layout.size.width) -| clearance);
        const inner_left = pane.x -| clearance;
        const inner_right = @min(right_edge, pane.right() + clearance);
        const lower_edge = if (layout.pane_layout.arrangement == .panoramic and side == .before) layout.panes.get(.after).y - reach else geometry.panesEnd(layout.panes);
        const outside: [4]SheetRect = .{
            .{ .x = left_edge, .y = pane.y - reach, .width = right_edge - left_edge, .height = reach },
            .{ .x = inner_right, .y = pane.y, .width = right_edge - inner_right, .height = pane.height },
            .{ .x = left_edge, .y = pane.y, .width = inner_left -| left_edge, .height = pane.height },
            .{ .x = pane.x, .y = pane.bottom(), .width = pane.width, .height = lower_edge -| pane.bottom() },
        };
        for (details) |*region_detail| {
            const mark = region_detail.marks.get(side) orelse continue;
            const used = placed.items;
            const lanes = switch (layout.gutter) {
                .plain => outside[1..3],
                .ribbons => if (side == .before) outside[2..3] else outside[1..2],
            };
            const preferred = if (mark.y == pane.y and pane.width >= diameter)
                placement.placeOutside(mark, outside[0], diameter, used)
            else
                levelWithMark(mark, lanes, diameter, used);
            const route = routing.routeBadge(mark, preferred orelse nearestOutside(mark, &outside, diameter, used), image, crop, diameter, used);
            region_detail.badges.set(side, route);
            if (route.position()) |position| placed.appendAssumeCapacity(position);
        }
    }
}

/// Returns the space a badge keeps from a pane's edge, which is nonzero only
/// when a pane is thinner than an overview badge.
fn thinPaneClearance(panes: geometry.SideRects, pane_layout: PaneLayout) usize {
    const thin = @min(panes.get(.before).width, panes.get(.after).width) < overviewDiameter(pane_layout);
    return if (thin) pane_layout.toSheet(thin_badge_gap) else 0;
}

// The flank of a side's pane that faces the gutter between side-by-side
// panes, so its outside lane ends at the other pane; null on a panoramic
// sheet. The other flank's lane reaches the sheet's edge.
fn gutterFlank(arrangement: geometry.Arrangement, side: value.Side) ?value.Flank {
    if (arrangement == .panoramic) return null;
    return switch (side) {
        .before => .right,
        .after => .left,
    };
}

fn levelWithMark(mark: SheetRect, lanes: []const SheetRect, diameter: usize, obstacles: []const SheetRect) ?SheetRect {
    var level: [2]SheetRect = undefined;
    for (level[0..lanes.len], lanes) |*level_lane, lane| {
        if (lane.height < diameter) {
            level_lane.* = lane;
            continue;
        }
        level_lane.* = .{
            .x = lane.x,
            .y = placement.centeredAlong(.row, mark, lane, diameter),
            .width = lane.width,
            .height = diameter,
        };
    }
    return nearestOutside(mark, level[0..lanes.len], diameter, obstacles);
}

fn nearestOutside(mark: SheetRect, bounds: []const SheetRect, diameter: usize, obstacles: []const SheetRect) ?SheetRect {
    var best: ?SheetRect = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (bounds) |area| {
        const candidate = placement.placeOutside(mark, area, diameter, obstacles) orelse continue;
        const distance = candidate.distanceSquared(mark);
        if (distance >= best_distance) continue;
        best = candidate;
        best_distance = distance;
    }
    return best;
}

// Places the badges of focus window `group` on one side, if it shows that side.
fn placeFocus(details: []Detail, storage: []SheetRect, image: Image, focus: *const Focus, side: value.Side, group: usize, caption_size: usize, pane_layout: PaneLayout) void {
    const crop = focus.crops.get(side) orelse return;
    const pane = crop.target;
    const caption_width = textWidth(text.caption_face, caption_size, focus.captions.get(side).bytes()) + caption_padding;
    const row_bottom = focus.rows.end();
    const diameter = badgeDiameter(pane_layout);
    const reach = focusHeaderReach(pane_layout);
    var placed: std.ArrayList(SheetRect) = .initBuffer(storage);
    placed.appendAssumeCapacity(.{ .x = pane.x, .y = pane.y -| reach, .width = caption_width, .height = reach });
    for (details) |region_detail| {
        const shown = region_detail.focusMarks();
        if (shown.focus != group) continue;
        if (shown.marks.get(side)) |mark| placed.appendAssumeCapacity(mark);
    }
    const marks = placed.items[1..];
    const header: SheetRect = .{ .x = pane.x, .y = pane.y -| reach, .width = focus_slot_width, .height = reach };
    const beside: SheetRect = .{ .x = pane.right(), .y = pane.y, .width = focus_slot_width - pane.width, .height = pane.height };
    const below: SheetRect = .{ .x = pane.x, .y = pane.bottom(), .width = pane.width, .height = row_bottom - pane.bottom() };
    for (details) |*region_detail| {
        const shown = region_detail.focusMarksPtr();
        if (shown.focus != group) continue;
        const mark = shown.marks.get(side) orelse continue;
        const used = placed.items;
        const lower = placement.placeOutside(mark, beside, diameter, used) orelse placement.placeOutside(mark, below, diameter, used);
        var route = routing.routeBadge(mark, placement.placeOutside(mark, header, diameter, used) orelse lower, image, crop, diameter, used);
        // A badge that ends in the header over a mark above its own reads as
        // that change's, so it gives way to the route from beside or below;
        // it stays only when neither has room, so no badge is lost.
        if (route.position()) |position| if (header.overlaps(position) and overMarkAbove(position, marks, mark)) {
            if (lower) |spot| route = routing.routeBadge(mark, spot, image, crop, diameter, used);
        };
        shown.badges.set(side, route);
        if (route.position()) |position| placed.appendAssumeCapacity(position);
    }
}

// Reports whether a header spot shares columns with a mark of the focus row
// whose top is above `own`'s top.
fn overMarkAbove(spot: SheetRect, marks: []const SheetRect, own: SheetRect) bool {
    const columns = value.Axis.column.extent(spot);
    for (marks) |other| {
        if (other.y < own.y and value.extentsOverlap(columns, value.Axis.column.extent(other))) return true;
    }
    return false;
}

/// A badge's outside diameter: its inner radius and ring on either side of
/// a center pixel.
fn outerDiameter(radius: BaseUnit, pane_layout: PaneLayout) usize {
    return 2 * pane_layout.toSheet(radius.plus(draw.badge_ring)) + 1;
}

test "small panes enlarge by an integer and keep badges clear of their boxes" {
    const min_preview_side = geometry.min_preview_side;
    const offsetMark = geometry.offsetMark;
    const Size = value.Size;
    const source: Size = .{ .width = 124, .height = 114 };
    const pane_layout = PaneLayout.init(source, source);
    const panes = pane_layout.panes(source, source);
    try std.testing.expect(panes.get(.before).width >= min_preview_side and panes.get(.before).height >= min_preview_side);
    try std.testing.expectEqual(@as(usize, 0), panes.get(.before).height % source.height);
    const gap = geometry.gutterWidth(panes);
    try std.testing.expect(gap >= geometry.min_gutter and gap <= @divFloor(panes.get(.before).width, 4));
    for ([_][2]usize{ .{ 60, 50 }, .{ 60, 0 }, .{ 0, 0 } }) |at| {
        const mark = offsetMark(.{ .x = at[0], .y = at[1], .width = 2, .height = 2 }, panes.get(.after), source).?;
        const badge = placement.place(mark, panes.get(.after), badgeDiameter(pane_layout), &.{}).?;
        try std.testing.expect(!badge.overlaps(mark));
        try std.testing.expect(badge.x >= panes.get(.after).x and badge.y >= panes.get(.after).y);
        try std.testing.expect(badge.right() <= panes.get(.after).right() and badge.bottom() <= panes.get(.after).bottom());
        if (at[1] != 0) try std.testing.expect(badge.bottom() <= mark.y) else if (at[0] != 0) try std.testing.expect(badge.right() <= mark.x);
    }
    try std.testing.expect(placement.place(panes.get(.after), panes.get(.after), badgeDiameter(pane_layout), &.{}) == null);
}

test "badge digits preserve native bold bitmap coverage" {
    const palette = drawing.palette;
    const Pixel = value.Pixel;
    const page = palette.page;
    const pane_layout = PaneLayout.init(.{ .width = 900, .height = 12 }, .{ .width = 900, .height = 12 });
    const diameter = overviewDiameter(pane_layout);
    const bounds: SheetRect = .{ .x = 0, .y = 0, .width = diameter, .height = diameter };
    const storage = try std.testing.allocator.alloc(Pixel, diameter);
    defer std.testing.allocator.free(storage);
    const base = palette.Mark.changed.tint();
    for ("0123456789") |digit| {
        const g = text.glyph(drawing.canvas.badge_face, digit);
        const x = @divFloor(diameter - g.width, 2);
        const y = @divFloor(diameter - g.height, 2);
        for (0..g.height) |gy| {
            @memset(storage, page);
            drawBadge(.{ .pixels = storage, .y = y + gy }, bounds, .changed, &.{digit}, pane_layout);
            for (0..g.width) |gx| {
                const alpha: u16 = g.alpha(gx, gy);
                for (0..3) |channel| {
                    const expected: u8 = @intCast(value.divRound(@as(u16, base[channel]) * (text.max_alpha - alpha) + 255 * alpha, text.max_alpha));
                    try std.testing.expectEqual(expected, storage[x + gx][channel]);
                }
            }
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
