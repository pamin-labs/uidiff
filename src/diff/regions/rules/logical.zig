//! Joins stacked, shifted and tightly enclosed parts of a visible edit.

const std = @import("std");
const candidate = @import("../candidate.zig");
const collector = @import("../collector.zig");
const device = @import("device.zig");
const Pass = @import("pass.zig").Pass;
const text_lines = @import("text_lines.zig");
const value = @import("../../../value.zig");
const cards = @import("../../cards.zig");
const detect = @import("../../detect.zig");
const pixel = @import("../../pixel.zig");
const Scale = value.Scale;
const Box = value.Box;
const Region = value.Region;
const Image = value.Image;

const stack_overlap = 0.5;

const sideways_explained_percent = 90;

const sideways_agreement_percent = 98;

const percent_scale = 100;

const stack_gap = value.CssPx.init(20);

// Only compact cards can connect vertically separated marks. A wide panel
// or a tall list can contain multiple unrelated rows.
const compact_card_height = value.CssPx.init(128);

const compact_card_width = value.CssPx.init(360);

// Bound outline work across merge restarts.
const max_card_probes = value.max_regions * value.max_regions;

const card_corner_reach = value.CssPx.init(20);

const blank_tolerance = 24;

const max_sideways_shift_px = 256;

const shift_samples = 9;

const shift_columns = 512;

const shift_min_pixels = 16;

/// Joins the retained boxes that together describe a single visible edit.
/// Applies to more than one candidate. Asserts count is within storage.
pub fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    if (count <= 1) return count;
    const boxes = storage[0..count];
    const pair, const scale = .{ pass.pair, pass.scale };
    var kept = boxes.len;
    var card_probes: usize = if (pass.moves.len == 0) max_card_probes else 0;
    var i: usize = 0;
    while (i < kept) {
        var j = i + 1;
        while (j < kept) {
            const a = boxes[i].region;
            const b = boxes[j].region;
            const related = text_lines.sameLine(a, b, pair, pass.line_height_px) or
                stacked(a, b, pair, scale.toDevice(stack_gap)) or
                shiftedSideways(a, b, pair);
            const card = if (related or card_probes == 0) null else card: {
                card_probes -= 1;
                break :card commonCard(a, b, pair, scale);
            };
            if (!related and card == null) {
                j += 1;
                continue;
            }
            kept = candidate.merge(boxes, kept, i, j);
            if (card) |box| {
                boxes[i].region.before = box;
                boxes[i].region.after = box;
                kept = removeCardParts(boxes[0..kept], i, box);
            }
            i = 0;
            j = 1;
        }
        i += 1;
    }
    return kept;
}

// Out of line because inlining measured larger on the Linux musl CLIs with
// Zig 0.17.1; see PR #105.
noinline fn commonCard(a: Region, b: Region, pair: value.Pair, scale: value.Scale) ?Box {
    const before_a = a.before orelse return null;
    const before_b = b.before orelse return null;
    const after_a = a.after orelse return null;
    const after_b = b.after orelse return null;
    if (!std.meta.eql(before_a, after_a) or !std.meta.eql(before_b, after_b)) return null;
    const overlap = device.overlapAlong(.column, before_a, before_b);
    const gap_px = -device.overlapAlong(.row, before_a, before_b);
    if (overlap <= 0 or gap_px < 0 or gap_px > scale.toDevice(stack_gap)) return null;
    const ink = Box.unite(before_a, before_b).?;
    const max_height = scale.toDevice(compact_card_height);
    const max_width = scale.toDevice(compact_card_width);
    if (ink.height >= max_height or ink.width >= max_width) return null;
    const ink_columns: value.ColumnRange = .{ .x = device.index(ink.x), .width = device.index(ink.width) };
    const y: usize = device.index(ink.y);
    const search = cards.CardSearch.compact(ink_columns, max_height, scale.toDevice(card_corner_reach));
    const before_card = cards.enclosingCard(pair.before, ink_columns, pixel.fullWidth(pair.before), y, search) orelse return null;
    if (before_card.bottom() < @as(usize, device.index(ink.bottom())) or
        @as(f64, @floatFromInt(before_card.width)) > max_width) return null;
    const after_card = cards.enclosingCard(pair.after, ink_columns, pixel.fullWidth(pair.after), y, search) orelse return null;
    if (!std.meta.eql(before_card, after_card)) return null;
    return Box.fromRect(before_card);
}

fn removeCardParts(boxes: []candidate.Candidate, card: usize, cover: Box) usize {
    var kept: usize = 0;
    for (boxes, 0..) |part, index| {
        if (index != card) {
            if (part.region.before) |before_box| if (part.region.after) |after_box| {
                const same_position = std.meta.eql(before_box, after_box);
                if (same_position and cover.contains(before_box)) continue;
            };
        }
        boxes[kept] = part;
        kept += 1;
    }
    return kept;
}

fn stacked(a: Region, b: Region, pair: value.Pair, max_gap_px: f64) bool {
    if ((a.before == null) != (b.before == null) or (a.after == null) != (b.after == null)) return false;
    if (a.before != null and a.after != null) return false;
    const box_a = a.before orelse a.after orelse return false;
    const box_b = b.before orelse b.after orelse return false;
    const image = if (a.before != null) pair.before else pair.after;
    const shared = device.overlapAlong(.column, box_a, box_b);
    if (shared < stack_overlap * @min(box_a.width, box_b.width)) return false;
    const upper, const lower = if (box_a.y <= box_b.y) .{ box_a, box_b } else .{ box_b, box_a };
    const gap_px = lower.y - upper.bottom();
    if (gap_px > max_gap_px) return false;
    if (gap_px <= 0) return true;
    // The collector has already bounded these whole pixel boxes to their image.
    const left: usize = device.index(@min(box_a.x, box_b.x));
    const right: usize = device.index(@max(box_a.right(), box_b.right()));
    const columns: value.ColumnRange = .{ .x = left, .width = right - left };
    // Edge coverage can finish one row beyond the component bounds.
    const first: usize = device.index(upper.bottom() + 1);
    const end: usize = device.index(@max(upper.bottom() + 1, lower.y - 1));
    for (first..end) |y| {
        const row = image.rowRun(y, columns);
        for (row[1..]) |p_ink| if (detect.channelDelta(p_ink, row[0]) > blank_tolerance) return false;
    }
    return true;
}

// Out of line because inlining measured larger on the Linux musl CLIs with
// Zig 0.17.1; see PR #105.
noinline fn shiftedSideways(a: Region, b: Region, pair: value.Pair) bool {
    const before_a = a.before orelse return false;
    const before_b = b.before orelse return false;
    const after_a = a.after orelse return false;
    const after_b = b.after orelse return false;
    if (@abs(before_a.y - before_b.y) > 1 or @abs(before_a.bottom() - before_b.bottom()) > 1 or before_a.y != after_a.y or before_b.y != after_b.y) return false;
    // The collector has already bounded these whole pixel boxes to their image.
    const left: usize = device.index(@min(before_a.x, before_b.x));
    const right: usize = device.index(@min(@max(before_a.right(), before_b.right()), @as(f64, @floatFromInt(pair.common().width))));
    const top: usize = device.index(@min(before_a.y, before_b.y));
    const height: usize = device.index(@max(before_a.bottom(), before_b.bottom()) - @as(f64, @floatFromInt(top)));
    if (right <= left + 2 or height == 0 or top + height > pair.common().height) return false;
    const reach: usize = device.index(@min(max_sideways_shift_px, @max(before_a.width, before_b.width)));
    const count: usize = @min(shift_samples, height);
    for (1..reach + 1) |distance| {
        for ([_]bool{ false, true }) |rightward| {
            const start = if (rightward) @max(left, distance) else left;
            const end = if (rightward) right else @min(right, pair.before.width -| distance);
            if (start >= end) continue;
            const source = if (rightward) left -| distance else left + distance;
            // start < end, so every sampled column count and stride is positive.
            const stride: usize = @divCeil(end - start, shift_columns);
            const middle = shiftEvidence(pair.before.row(top + @divFloor(height, 2)), pair.after.row(top + @divFloor(height, 2)), start, end, source, stride);
            if (2 * middle.explained < middle.changed or middle.same == 0) continue;
            var seen: usize = 0;
            var same: usize = 0;
            var changed: usize = 0;
            var explained: usize = 0;
            for (0..count) |i| {
                const y = top + @divFloor((2 * i + 1) * height, 2 * count);
                const row = shiftEvidence(pair.before.row(y), pair.after.row(y), start, end, source, stride);
                seen += @divCeil(end - start, stride);
                same += row.same;
                changed += row.changed;
                explained += row.explained;
            }
            if (changed >= shift_min_pixels and percent_scale * explained >= sideways_explained_percent * changed and percent_scale * same >= sideways_agreement_percent * seen) return true;
        }
    }
    return false;
}

fn shiftEvidence(before_row: []const value.Pixel, after_row: []const value.Pixel, start: usize, end: usize, source: usize, stride: usize) struct { changed: usize, explained: usize, same: usize } {
    const original = before_row[start..end];
    const shifted = before_row[source..][0..original.len];
    const current = after_row[start..end];
    var same: usize = 0;
    var changed: usize = 0;
    var explained: usize = 0;
    var i: usize = 0;
    while (i < current.len) : (i += stride) {
        const match = value.samePixel(current[i], shifted[i]);
        const different = !value.samePixel(current[i], original[i]);
        same += @intFromBool(match);
        changed += @intFromBool(different);
        explained += @intFromBool(different and match);
    }
    return .{ .changed = changed, .explained = explained, .same = same };
}

test "one-sided stacks join across a blank seam but keep painted rows separate" {
    const canvas = @import("uidiff_test_canvas").Painters(Image);
    const ink: value.Pixel = .{ 80, 90, 140, 255 };
    var page = try canvas.Canvas.init(55, 52);
    defer page.deinit();
    page.fill(4, 4, 36, 8, ink);
    page.fill(6, 29, 36, 15, ink);
    const image = page.view;
    const parts = [_]candidate.Candidate{
        .{ .region = .{ .after = Box.fromPixels(4, 4, 36, 8) }, .pixels = 288 },
        .{ .region = .{ .after = Box.fromPixels(6, 29, 36, 15) }, .pixels = 540 },
    };
    var boxes = parts;
    var pass = Pass.init(.{ .before = image, .after = image }, .one, &.{}, collector.min_region_pixels);
    try std.testing.expectEqual(@as(usize, 1), apply(&pass, &boxes, boxes.len));
    boxes = parts;
    page.row(20)[20] = ink;
    try std.testing.expectEqual(@as(usize, 2), apply(&pass, &boxes, boxes.len));
}

test "joined compact card edits leave the row move beside them" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const moves = @import("../moves.zig");
    var before, var after = try canvas.compactCardEdits();
    defer before.deinit();
    defer after.deinit();
    const label = Box.fromPixels(52, 44, 56, 12);
    const label_box = Box.fromPixels(52, 70, 82, 22);
    var candidates = [_]candidate.Candidate{
        .{ .region = .{ .before = label, .after = label }, .pixels = 4 },
        .{ .region = .{ .before = label_box, .after = label_box }, .pixels = 4 },
    };
    var row_moves = [_]value.Move{.{
        .before = .{ .y = 56, .height = 32 },
        .after = .{ .y = 74, .height = 32 },
        .columns = .{ .x = 160, .width = 24 },
    }};
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &row_moves, collector.min_region_pixels);
    const count = apply(&pass, &candidates, candidates.len);
    var edits: [candidates.len]value.Region = undefined;
    for (edits[0..count], candidates[0..count]) |*edit, entry| edit.* = entry.region;
    try std.testing.expectEqual(@as(usize, 1), moves.keepMoves(&row_moves, edits[0..count], .one, pass.padding_px, moves.scrollLimit(.one, std.math.inf(f64))));
}

test {
    std.testing.refAllDecls(@This());
}
