//! Joins clipped and fully visible corners along continuous outlines.

const std = @import("std");
const candidate = @import("../candidate.zig");
const collector = @import("../collector.zig");
const cards = @import("../../cards.zig");
const device = @import("device.zig");
const Pass = @import("pass.zig").Pass;
const scrim = @import("scrim.zig");
const value = @import("../../../value.zig");
const Scale = value.Scale;
const Box = value.Box;
const Region = value.Region;
const Image = value.Image;

/// Selects the start or end edge along an axis.
const RailEnd = enum { start, end };

/// A rail runs along `axis` between two corners; `exterior` is the side of
/// the rail, across that axis, where the outline's outside lies.
const RailDirection = struct { axis: value.Axis, exterior: RailEnd };

/// A complete rectangular outline has a mark at each of its corners.
const outline_corners = 4;

const corner_overlap = 0.75;

const corner_rail_contrast = 36;

const corner_join_rounding = 2;

const corner_join_reach_px = 4;

const max_corner_rail = value.CssPx.init(2048);

/// Groups stationary corner changes when the unchanged straight edges connect
/// them. Applies to more than one candidate. Asserts count is within storage.
/// Out of line because inlining measured larger on the Linux musl CLIs with
/// Zig 0.17.1; see PR #105.
pub noinline fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    if (count <= 1) return count;
    const boxes = storage[0..count];
    const pair, const scale = .{ pass.pair, pass.scale };
    var kept = boxes.len;
    const line_height_px = pass.line_height_px;
    const max_rail = scale.toDevice(max_corner_rail);
    if (kept == 2 and croppedCorners(boxes, pair, line_height_px, pass.padding_px, max_rail)) return candidate.merge(boxes, kept, 0, 1);
    var i: usize = 0;
    while (i + outline_corners <= kept) : (i += 1) {
        const first = corner(boxes[i].region, line_height_px) orelse continue;
        if (outlineCorners(boxes[i + 1 .. kept], pair, first, line_height_px, max_rail)) |others| {
            // The indexes are relative to the suffix and sorted largest first.
            for (others) |j| kept = candidate.merge(boxes, kept, i, i + 1 + j);
        }
    }
    return kept;
}

fn corner(region: Region, line_height_px: f64) ?Box {
    const box = candidate.stationaryBox(region) orelse return null;
    return if (@max(box.width, box.height) <= line_height_px) box else null;
}

fn outlineCorners(boxes: []const candidate.Candidate, pair: value.Pair, top: Box, line_height_px: f64, max_rail: f64) ?[3]usize {
    for (boxes, 0..) |right_candidate, j| {
        const right = corner(right_candidate.region, line_height_px) orelse continue;
        if (right.x <= top.right() or !sameRange(.row, top, right)) continue;
        for (boxes, 0..) |bottom_candidate, k| {
            const bottom = corner(bottom_candidate.region, line_height_px) orelse continue;
            if (bottom.y <= top.bottom() or !sameRange(.column, top, bottom)) continue;
            for (boxes, 0..) |lower_right_candidate, l| {
                const lower_right = corner(lower_right_candidate.region, line_height_px) orelse continue;
                if (!sameRange(.row, bottom, lower_right) or
                    !sameRange(.column, right, lower_right)) continue;
                if (!tracedOutline(pair, top, right, bottom, lower_right, max_rail)) continue;
                var order = [3]usize{ j, k, l };
                std.sort.insertion(usize, &order, {}, std.sort.desc(usize));
                return order;
            }
        }
    }
    return null;
}

fn croppedCorners(boxes: []const candidate.Candidate, pair: value.Pair, line_height_px: f64, clip_slack: f64, max_rail: f64) bool {
    if (!device.sameSize(pair)) return false;
    const box_a = corner(boxes[0].region, line_height_px) orelse return false;
    const box_b = corner(boxes[1].region, line_height_px) orelse return false;
    const left, const right = if (box_a.x < box_b.x) .{ box_a, box_b } else .{ box_b, box_a };
    const height: f64 = @floatFromInt(pair.before.height);
    if (height - @min(left.bottom(), right.bottom()) > clip_slack or
        !sameRange(.row, left, right)) return false;
    return rail(pair, left, right, .{ .axis = .column, .exterior = .start }, max_rail);
}

fn tracedOutline(pair: value.Pair, top: Box, right: Box, bottom: Box, lower_right: Box, max_rail: f64) bool {
    if (rail(pair, top, right, .{ .axis = .column, .exterior = .start }, max_rail) and
        rail(pair, bottom, lower_right, .{ .axis = .column, .exterior = .end }, max_rail) and
        rail(pair, top, bottom, .{ .axis = .row, .exterior = .start }, max_rail) and
        rail(pair, right, lower_right, .{ .axis = .row, .exterior = .end }, max_rail)) return true;

    // Collector boxes use whole non-negative coordinates within the source image.
    const mid_x: usize = device.index((top.right() + right.x) / 2);
    const mid_y: usize = device.index((top.bottom() + bottom.y) / 2);
    const top_y: usize = device.index(top.y);
    const top_end: usize = device.index(top.bottom());
    const bottom_y: usize = device.index(bottom.y);
    const bottom_end: usize = device.index(bottom.bottom());
    const row = pair.before.row(mid_y);
    const left_x: usize = device.index(top.x);
    const left_end: usize = device.index(top.right());
    const right_x: usize = device.index(right.x);
    const right_end: usize = device.index(right.right());
    const above = pair.before.row(top_y -| 1)[mid_x];
    const outside = row[left_x -| 1];
    for (top_y..top_end) |y| {
        const ink = pair.before.row(y)[mid_x];
        if ((value.samePixel(ink, above) and value.samePixel(ink, outside)) or
            !hasInk(pair.before.rowRun(mid_y, .{ .x = left_x, .width = left_end - left_x }), ink) or
            !hasInk(pair.before.rowRun(mid_y, .{ .x = right_x, .width = right_end - right_x }), ink)) continue;
        for (bottom_y..bottom_end) |row_y| {
            if (value.samePixel(pair.before.row(row_y)[mid_x], ink)) return true;
        }
    }
    return false;
}

fn rail(pair: value.Pair, start: Box, end: Box, direction: RailDirection, max_rail: f64) bool {
    // The rail lies between the two corners. Collector boxes come from the
    // before image, which holds them; the after image may be smaller.
    if (!inside(pair.after, start) or !inside(pair.after, end)) return false;
    const along = direction.axis;
    const across = along.other();
    const rail_start = device.index(along.extent(start)[1]);
    const rail_end = device.index(along.extent(end)[0]);
    if (rail_start >= rail_end or @as(f64, @floatFromInt(rail_end - rail_start)) > max_rail) return false;
    const start_first, const start_end = across.extent(start);
    const end_first, const end_end = across.extent(end);
    const shared_first = device.index(@max(start_first, end_first));
    const shared_end = device.index(@min(start_end, end_end));
    if (shared_first >= shared_end) return false;
    const line_count = switch (across) {
        .row => pair.before.height,
        .column => pair.before.width,
    };
    const outside = switch (direction.exterior) {
        .start => if (shared_first != 0) shared_first - 1 else return false,
        .end => if (shared_end < line_count) shared_end else return false,
    };
    for (shared_first..shared_end) |line| {
        for (rail_start..rail_end) |x| {
            const ink = railPixel(pair.before, direction.axis, line, x);
            if (!value.samePixel(ink, railPixel(pair.after, direction.axis, line, x)) or
                scrim.toneDistance(ink, railPixel(pair.before, direction.axis, outside, x)) < corner_rail_contrast) break;
        } else {
            if (along == .row) return true;
            const before_row = pair.before.row(line);
            if ((railTurns(pair.before, start, line, before_row[rail_start], .left, direction.exterior) and
                railTurns(pair.before, end, line, before_row[rail_end - 1], .right, direction.exterior)) or
                (railTurns(pair.after, start, line, before_row[rail_start], .left, direction.exterior) and
                    railTurns(pair.after, end, line, before_row[rail_end - 1], .right, direction.exterior))) return true;
        }
    }
    return false;
}

/// The pixel at position x along a rail on the given line of an axis.
fn railPixel(image: Image, axis: value.Axis, line: usize, x: usize) value.Pixel {
    return switch (axis) {
        .column => image.row(line)[x],
        .row => image.row(x)[line],
    };
}

fn inside(image: Image, box: Box) bool {
    return box.right() <= @as(f64, @floatFromInt(image.width)) and box.bottom() <= @as(f64, @floatFromInt(image.height));
}

fn railTurns(image: Image, corner_box: Box, y: usize, ink: value.Pixel, flank: cards.Flank, exterior: RailEnd) bool {
    const left: usize = device.index(corner_box.x);
    const right: usize = device.index(corner_box.right());
    const outside = switch (flank) {
        .left => if (left != 0) left - 1 else return false,
        .right => if (right < image.width) right else return false,
    };
    const interior_y: usize = device.index(if (exterior == .start) corner_box.bottom() - 1 else corner_box.y);
    const leg_y = @min(y, interior_y) + @divCeil(value.shift(y, interior_y), 2);
    if (leg_y == y) return false;
    const leg = image.row(leg_y);
    if (scrim.toneDistance(ink, leg[outside]) < corner_rail_contrast) return false;
    const start = if (flank == .left) left else @max(left, right -| corner_join_reach_px);
    const end = if (flank == .left) @min(right, left + corner_join_reach_px) else right;
    for (start..end) |x| {
        for (@min(y, leg_y)..@max(y, leg_y) + 1) |row| {
            if (scrim.toneDistance(image.row(row)[x], ink) > corner_join_rounding) break;
        } else return true;
    }
    return false;
}

fn sameRange(axis: value.Axis, a: Box, b: Box) bool {
    const a_first, const a_end = axis.extent(a);
    const b_first, const b_end = axis.extent(b);
    return device.overlapAlong(axis, a, b) >= corner_overlap * @max(a_end - a_first, b_end - b_first);
}

fn hasInk(row: []const value.Pixel, ink: value.Pixel) bool {
    for (row) |p| if (value.samePixel(p, ink)) return true;
    return false;
}

test "four corners follow a continuous outline even when its straight edges differ in color" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(250, 150);
    defer before.deinit();
    var after = try canvas.Canvas.init(250, 150);
    defer after.deinit();
    const boxes = [_]Box{
        Box.fromPixels(32, 26, 14, 14),
        Box.fromPixels(202, 26, 14, 14),
        Box.fromPixels(32, 116, 14, 14),
        Box.fromPixels(202, 116, 14, 14),
    };
    var edits: [boxes.len]candidate.Candidate = undefined;
    for ([_]canvas.Canvas{ before, after }) |image| {
        image.fill(32, 28, 184, 3, .{ 60, 90, 150, 255 });
        image.fill(32, 124, 184, 3, .{ 120, 90, 62, 255 });
        for ([_]usize{ 32, 214 }) |x| {
            image.fill(x, 28, 2, 12, .{ 60, 90, 150, 255 });
            image.fill(x, 116, 2, 11, .{ 120, 90, 62, 255 });
        }
        image.fill(35, 40, 4, 76, canvas.inkShade(75, 4));
        image.fill(210, 40, 4, 76, canvas.inkShade(75, 4));
    }
    for (boxes, &edits) |box, *edit| {
        const x: usize = @intFromFloat(box.x);
        const y: usize = @intFromFloat(box.y);
        before.fill(x + 2, y + 3, 8, 6, canvas.inkShade(80, 4));
        after.fill(x + 3, y + 4, 6, 4, canvas.inkShade(80, 4));
        edit.* = .{ .region = .{ .before = box, .after = box }, .pixels = 8 };
    }
    var candidates = edits;
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(@as(usize, 1), apply(&pass, &candidates, candidates.len));
    for ([_]canvas.Canvas{ before, after }) |image| image.fill(104, 20, 16, 115, canvas.inkShade(255, 4));
    candidates = edits;
    try std.testing.expectEqual(edits.len, apply(&pass, &candidates, candidates.len));
    try std.testing.expectEqualDeep(edits, candidates);
}

test "an outline inside a narrower after image is read with each image's width" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(250, 150);
    defer before.deinit();
    var after = try canvas.Canvas.init(230, 150);
    defer after.deinit();
    const boxes = [_]Box{
        Box.fromPixels(32, 26, 14, 14),
        Box.fromPixels(202, 26, 14, 14),
        Box.fromPixels(32, 116, 14, 14),
        Box.fromPixels(202, 116, 14, 14),
    };
    var candidates: [boxes.len]candidate.Candidate = undefined;
    for ([_]canvas.Canvas{ before, after }) |image| {
        image.fill(32, 28, 184, 3, .{ 60, 90, 150, 255 });
        image.fill(32, 124, 184, 3, .{ 120, 90, 62, 255 });
        for ([_]usize{ 32, 214 }) |x| {
            image.fill(x, 28, 2, 12, .{ 60, 90, 150, 255 });
            image.fill(x, 116, 2, 11, .{ 120, 90, 62, 255 });
        }
        image.fill(35, 40, 4, 76, canvas.inkShade(75, 4));
        image.fill(210, 40, 4, 76, canvas.inkShade(75, 4));
    }
    for (boxes, &candidates) |box, *edit| {
        const x: usize = @intFromFloat(box.x);
        const y: usize = @intFromFloat(box.y);
        before.fill(x + 2, y + 3, 8, 6, canvas.inkShade(80, 4));
        after.fill(x + 3, y + 4, 6, 4, canvas.inkShade(80, 4));
        edit.* = .{ .region = .{ .before = box, .after = box }, .pixels = 8 };
    }
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(@as(usize, 1), apply(&pass, &candidates, candidates.len));
}

test "corners outside a narrower after image do not form an outline" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(250, 150);
    defer before.deinit();
    var after = try canvas.Canvas.init(125, 150);
    defer after.deinit();
    const boxes = [_]Box{
        Box.fromPixels(32, 26, 14, 14),
        Box.fromPixels(202, 26, 14, 14),
        Box.fromPixels(32, 116, 14, 14),
        Box.fromPixels(202, 116, 14, 14),
    };
    before.fill(32, 28, 184, 3, .{ 60, 90, 150, 255 });
    before.fill(32, 124, 184, 3, .{ 120, 90, 62, 255 });
    for ([_]usize{ 32, 214 }) |x| {
        before.fill(x, 28, 2, 12, .{ 60, 90, 150, 255 });
        before.fill(x, 116, 2, 11, .{ 120, 90, 62, 255 });
    }
    var candidates: [boxes.len]candidate.Candidate = undefined;
    for (boxes, &candidates) |box, *edit| edit.* = .{ .region = .{ .before = box, .after = box }, .pixels = 8 };
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(boxes.len, apply(&pass, &candidates, candidates.len));
}

test "viewport clipped corners join only across a continuous straight edge" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(250, 64);
    defer before.deinit();
    var after = try canvas.Canvas.init(250, 64);
    defer after.deinit();
    const a = Box.fromPixels(32, 45, 14, 19);
    const b = Box.fromPixels(202, 45, 14, 19);
    const edits = [_]candidate.Candidate{
        .{ .region = .{ .before = a, .after = a }, .pixels = 8 },
        .{ .region = .{ .before = b, .after = b }, .pixels = 8 },
    };
    for ([_]canvas.Canvas{ before, after }, [_]usize{ 8, 4 }) |image, shape| {
        image.fill(32, 48, 184, 5, canvas.inkShade(88, 4));
        image.fill(32, 48, 2, 12, canvas.inkShade(88, 4));
        image.fill(214, 48, 2, 12, canvas.inkShade(88, 4));
        image.fill(34, 55, shape, 9, canvas.inkShade(68, 4));
        image.fill(205, 55, shape, 9, canvas.inkShade(68, 4));
    }
    var candidates = edits;
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(@as(usize, 1), apply(&pass, &candidates, candidates.len));
    for ([_]canvas.Canvas{ before, after }) |image| image.fill(116, 44, 18, 20, canvas.inkShade(255, 4));
    candidates = edits;
    try std.testing.expectEqual(edits.len, apply(&pass, &candidates, candidates.len));
    try std.testing.expectEqualDeep(edits, candidates);
}

test "unrelated bottom-clipped labels on one footer stay separate" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(280, 90);
    defer before.deinit();
    var after = try canvas.Canvas.init(280, 90);
    defer after.deinit();
    for ([_]canvas.Canvas{ before, after }, [_]usize{ 3, 4 }) |image, seed| {
        image.fill(0, 73, 280, 17, .{ 37, 40, 49, 255 });
        image.line(24, 70, 80, seed, 190);
        image.line(204, 250, 80, seed + 6, 190);
    }
    const a = Box.fromPixels(24, 73, 46, 17);
    const b = Box.fromPixels(204, 73, 46, 17);
    const edits = [_]candidate.Candidate{
        .{ .region = .{ .before = a, .after = a }, .pixels = 8 },
        .{ .region = .{ .before = b, .after = b }, .pixels = 8 },
    };
    var candidates = edits;
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(edits.len, apply(&pass, &candidates, candidates.len));
    try std.testing.expectEqualDeep(edits, candidates);
}

test "glyph stems below a divider do not close the corners" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(280, 90);
    defer before.deinit();
    var after = try canvas.Canvas.init(280, 90);
    defer after.deinit();
    const ink: value.Pixel = .{ 51, 51, 51, 255 };
    for ([_]canvas.Canvas{ before, after }) |image| {
        image.fill(24, 73, 226, 1, ink);
        image.fill(26, 80, 2, 5, ink);
        image.fill(247, 80, 2, 5, ink);
    }
    after.fill(29, 82, 6, 5, ink);
    after.fill(239, 82, 6, 5, ink);
    const a = Box.fromPixels(24, 73, 46, 17);
    const b = Box.fromPixels(204, 73, 46, 17);
    var edits = [_]candidate.Candidate{
        .{ .region = .{ .before = a, .after = a }, .pixels = 8 },
        .{ .region = .{ .before = b, .after = b }, .pixels = 8 },
    };
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(edits.len, apply(&pass, &edits, edits.len));
}

test "corner rail reach follows logical scale at double density" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var image = try canvas.Canvas.init(2700, 54);
    defer image.deinit();
    const ink = canvas.inkShade(63, 4);
    image.fill(22, 39, 2592, 2, ink);
    image.fill(22, 39, 1, 13, ink);
    image.fill(2613, 39, 1, 13, ink);
    const a = Box.fromPixels(20, 36, 16, 18);
    const b = Box.fromPixels(2600, 36, 16, 18);
    var edits = [_]candidate.Candidate{
        .{ .region = .{ .before = a, .after = a }, .pixels = 8 },
        .{ .region = .{ .before = b, .after = b }, .pixels = 8 },
    };
    var single = Pass.init(.{ .before = image.view, .after = image.view }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(edits.len, apply(&single, &edits, edits.len));
    var double = Pass.init(.{ .before = image.view, .after = image.view }, Scale.parse("2").?, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(@as(usize, 1), apply(&double, &edits, edits.len));
}

test {
    std.testing.refAllDecls(@This());
}
