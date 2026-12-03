//! Finds card and panel outlines around aligned ink.
const std = @import("std");
const value = @import("../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;
const ColumnRange = value.ColumnRange;

/// Bounds the rule and corner probes for one card search.
pub const CardSearch = struct {
    reach: usize,
    minimum_width: usize,
    corner_reach: usize,

    /// Allows a displaced band to recover the full card outline.
    pub fn motion(ink: ColumnRange, pitch: usize) CardSearch {
        return .{ .reach = @min(pitch, max_motion_card_search_px), .minimum_width = 2 * ink.width, .corner_reach = motion_corner_reach_px };
    }

    /// Allows nearby fragments to recover a common compact outline.
    pub fn compact(ink: ColumnRange, reach: f64, corner_reach: f64) CardSearch {
        return .{
            .reach = @intFromFloat(@min(reach, max_compact_card_search_px)),
            .minimum_width = ink.width,
            .corner_reach = @intFromFloat(@min(corner_reach, max_panel_corner_radius_px)),
        };
    }
};

/// The left or right flank of an outline.
pub const Flank = enum { left, right };

const Edge = struct { left: usize, right: usize, color: Pixel };

const max_motion_card_search_px = 192;
// How far a displaced card's side may sit outside its top and bottom rules.
const motion_corner_reach_px = 16;
const max_compact_card_search_px = 512;
// Limit the number of top rules that can each trigger a bottom-rule scan.
const max_card_top_rules = 24;
const panel_corner_pitch_divisor = 2;
const max_panel_corner_radius_px = 48;
const max_corner_step_px = 4;
// Rasterized corners may have a few rows with no exact border color.
const max_corner_gap_rows = 4;
const min_card_height_px = 12;

/// Finds a card around a text-width alignment by requiring matching top and
/// bottom rules plus the two sides between them.
pub fn enclosingCard(image: Image, ink: ColumnRange, lane: ColumnRange, y: usize, search: CardSearch) ?value.PixelRect {
    if (search.minimum_width >= lane.width or search.reach < min_card_height_px) return null;
    var rules: usize = 0;
    for (0..search.reach + 1) |distance| {
        if (distance > y) break;
        const top = y - distance;
        const center = centerColumn(ink);
        if (top + 1 >= image.height or value.samePixel(image.row(top)[center], image.row(top + 1)[center])) continue;
        const edge = horizontalEdge(image, top, ink, lane, search.minimum_width) orelse continue;
        if (rules == max_card_top_rules) return null;
        rules += 1;
        const lower_limit = @min(image.height, top + search.reach + 1);
        for (@max(y, top + min_card_height_px)..@max(@max(y, top + min_card_height_px), lower_limit)) |bottom| {
            if (!value.samePixel(image.row(bottom)[center], edge.color) or
                value.samePixel(image.row(bottom - 1)[center], edge.color)) continue;
            const lower = horizontalEdge(image, bottom, ink, lane, search.minimum_width) orelse continue;
            if (edge.left != lower.left or edge.right != lower.right or !value.samePixel(edge.color, lower.color)) continue;
            const middle = top + @divFloor(bottom - top, 2);
            const box = outlineSides(image, middle, edge, lane, search.corner_reach) orelse continue;
            return .{ .x = box.x, .y = top, .width = box.width, .height = bottom - top + 1 };
        }
    }
    return null;
}

/// Recognizes the closing rule of a bordered sub-panel rather than a new
/// colored item. Its two edges continue vertically above the rule.
pub fn closesPanel(image: Image, ink: ColumnRange, y: usize) bool {
    if (y < 2 or ink.width == image.width) return false;
    const lane: ColumnRange = .{ .x = 0, .width = image.width };
    const edge = horizontalEdge(image, y, ink, lane, ink.width) orelse return false;
    if (edge.left >= ink.x or edge.right <= ink.end()) return false;
    const above = image.row(y - 1);
    const previous = image.row(y - 2);
    const left = edge.left;
    const right = edge.right - 1;
    return value.samePixel(above[left], edge.color) and value.samePixel(above[right], edge.color) and
        value.samePixel(previous[left], edge.color) and value.samePixel(previous[right], edge.color) and
        !value.samePixel(above[centerColumn(ink)], edge.color);
}

/// Recognizes a stationary closing rule and rounded sides around an inset list.
pub fn closesRoundedPanel(image: Image, ink: ColumnRange, y: usize, pitch: usize) bool {
    const lane: ColumnRange = .{ .x = 0, .width = image.width };
    const edge = horizontalEdge(image, y, ink, lane, ink.width) orelse return false;
    const reach = @min(@divFloor(pitch, panel_corner_pitch_divisor), max_panel_corner_radius_px);
    if (reach < 2 or y < reach) return false;
    const center = centerColumn(ink);
    if (value.samePixel(image.row(y - 1)[center], edge.color)) return false;
    return followsCorner(image, y, edge.left, edge.color, reach, .left) and
        followsCorner(image, y, edge.right - 1, edge.color, reach, .right);
}

fn followsCorner(image: Image, y: usize, start: usize, ink: Pixel, reach: usize, flank: Flank) bool {
    var traced_dx: usize = 0;
    var gap: usize = 0;
    var vertical: usize = 0;
    const extent = @min(reach, if (flank == .left) start else image.width - 1 - start);
    for (1..reach + 1) |rise| {
        const row = image.row(y - rise);
        const limit = @min(extent, traced_dx + max_corner_step_px * (gap + 1));
        const found = for (traced_dx..limit + 1) |dx| {
            const x = if (flank == .left) start - dx else start + dx;
            if (value.samePixel(row[x], ink)) break dx;
        } else {
            gap += 1;
            if (rise == 1 or gap > max_corner_gap_rows) return false;
            vertical = 0;
            continue;
        };
        vertical = if (found == traced_dx and gap == 0) vertical + 1 else 1;
        traced_dx = found;
        gap = 0;
    }
    return vertical >= 2;
}

fn horizontalEdge(image: Image, y: usize, ink: ColumnRange, lane: ColumnRange, minimum: usize) ?Edge {
    const row = image.row(y);
    const center = centerColumn(ink);
    const color = row[center];
    const limit = lane.end();
    if (value.samePixel(row[lane.x], color) and value.samePixel(row[limit - 1], color)) return null;
    var left = center;
    while (left > lane.x and value.samePixel(row[left - 1], color)) left -= 1;
    var right = center + 1;
    while (right < limit and value.samePixel(row[right], color)) right += 1;
    if (left > ink.x or right < ink.end() or right - left < minimum or
        left == lane.x or right == limit) return null;
    return .{ .left = left, .right = right, .color = color };
}

fn outlineSides(image: Image, middle: usize, edge: Edge, lane: ColumnRange, reach: usize) ?ColumnRange {
    const row = image.row(middle);
    const other = image.row(middle + 1);
    if (value.samePixel(row[edge.left + @divFloor(edge.right - edge.left, 2)], edge.color)) return null;
    const left_limit = @max(lane.x, edge.left -| reach);
    const right_limit = @min(lane.end(), edge.right + reach);
    const left = for (left_limit..edge.left + 1) |x| {
        if (value.samePixel(row[x], edge.color) and value.samePixel(other[x], edge.color)) break x;
    } else return null;
    const right = for (0..right_limit - edge.right + 1) |dx| {
        const x = right_limit - 1 - dx;
        if (value.samePixel(row[x], edge.color) and value.samePixel(other[x], edge.color)) break x + 1;
    } else return null;
    return .{ .x = left, .width = right - left };
}

// The column at the middle of the ink, where card edges are traced from.
fn centerColumn(ink: ColumnRange) usize {
    return ink.x + @divFloor(ink.width, 2);
}

test "a one pixel offset cannot establish rounded sides at the bottom row" {
    const canvas = @import("uidiff_test_canvas").Painters(Image);
    const height = 6;
    var page = try canvas.Canvas.init(16, height);
    defer page.deinit();
    page.fill(4, height - 1, 8, 1, .{ 130, 134, 140, 255 });
    const image = page.view;
    try std.testing.expect(!closesRoundedPanel(image, .{ .x = 5, .width = 6 }, height - 1, 1));
}

test "rounded panel sides connect to the rule rather than nearby ink" {
    const width = 96;
    const height = 48;
    const y: usize = height - 1;
    const ink: Pixel = .{ 130, 134, 140, 255 };
    const canvas = @import("uidiff_test_canvas").Painters(Image);
    var page = try canvas.Canvas.init(width, height);
    defer page.deinit();
    const image = page.view;
    const band: ColumnRange = .{ .x = 24, .width = 48 };
    page.fill(20, y, 56, 1, ink);
    page.fill(12, y - 16, 1, 4, ink);
    page.fill(83, y - 16, 1, 4, ink);
    try std.testing.expect(!closesRoundedPanel(image, band, y, 32));
    for (1..17) |rise| {
        const x = @as(usize, 20) - @min(rise, 8);
        page.row(y - rise)[x] = ink;
        page.row(y - rise)[width - x - 1] = ink;
    }
    try std.testing.expect(closesRoundedPanel(image, band, y, 32));
}

test {
    std.testing.refAllDecls(@This());
}
