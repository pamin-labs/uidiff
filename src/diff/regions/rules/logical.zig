//! Joins stacked, shifted and tightly enclosed parts of a visible edit.

const std = @import("std");
const candidate = @import("../candidate.zig");
const bounds = @import("bounds.zig");
const Pass = @import("pass.zig").Pass;
const text_lines = @import("text_lines.zig");
const value = @import("../../../value.zig");
const cards = @import("../../cards.zig");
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
pub noinline fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    if (count <= 1) return count;
    const boxes = storage[0..count];
    const pair, const scale = .{ pass.pair, pass.scale };
    var len = boxes.len;
    var card_probes: usize = if (pass.moves.len == 0) max_card_probes else 0;
    var i: usize = 0;
    while (i < len) {
        var j = i + 1;
        while (j < len) {
            const a = boxes[i].region;
            const b = boxes[j].region;
            const related = text_lines.sameLine(a, b, pair, pass.line_height_px) or
                stacked(a, b, pair, scale.devicePixels(stack_gap)) or
                shiftedSideways(a, b, pair);
            const card = if (related or card_probes == 0) null else card: {
                card_probes -= 1;
                break :card commonCard(a, b, pair, scale);
            };
            if (!related and card == null) {
                j += 1;
                continue;
            }
            len = candidate.merge(boxes, len, i, j);
            if (card) |box| {
                boxes[i].region.before = box;
                boxes[i].region.after = box;
                len = removeCardParts(boxes[0..len], i, box);
            }
            i = 0;
            j = 1;
        }
        i += 1;
    }
    return len;
}

noinline fn commonCard(a: Region, b: Region, pair: value.Pair, scale: value.Scale) ?Box {
    const p = a.before orelse return null;
    const q = b.before orelse return null;
    const r = a.after orelse return null;
    const s = b.after orelse return null;
    if (!std.meta.eql(p, r) or !std.meta.eql(q, s)) return null;
    const overlap = @min(p.right(), q.right()) - @max(p.x, q.x);
    const gap_px = @max(p.y, q.y) - @min(p.bottom(), q.bottom());
    if (overlap <= 0 or gap_px < 0 or gap_px > scale.devicePixels(stack_gap)) return null;
    const ink = Box.unite(p, q).?;
    const max_height = scale.devicePixels(compact_card_height);
    const max_width = scale.devicePixels(compact_card_width);
    if (ink.height >= max_height or ink.width >= max_width) return null;
    const ink_columns: pixel.ColumnRange = .{ .x = bounds.deviceIndex(ink.x), .width = bounds.deviceIndex(ink.width) };
    const y: usize = bounds.deviceIndex(ink.y);
    const search = cards.CardSearch.compact(ink_columns, max_height, scale.devicePixels(card_corner_reach));
    const old_card = cards.enclosingCard(pair.before, ink_columns, .{ .x = 0, .width = pair.before.width }, y, search) orelse return null;
    if (old_card.bottom() < @as(usize, bounds.deviceIndex(ink.bottom())) or
        @as(f64, @floatFromInt(old_card.width)) > max_width) return null;
    const new_card = cards.enclosingCard(pair.after, ink_columns, .{ .x = 0, .width = pair.after.width }, y, search) orelse return null;
    if (!std.meta.eql(old_card, new_card)) return null;
    return Box.fromPixels(old_card.x, old_card.y, old_card.width, old_card.height);
}

fn removeCardParts(boxes: []candidate.Candidate, card: usize, cover: Box) usize {
    var len: usize = 0;
    for (boxes, 0..) |part, index| {
        if (index != card) {
            if (part.region.before) |old| if (part.region.after) |new| {
                const same_position = std.meta.eql(old, new);
                if (same_position and cover.overlap(old) == old.width * old.height) continue;
            };
        }
        boxes[len] = part;
        len += 1;
    }
    return len;
}

fn stacked(a: Region, b: Region, pair: value.Pair, max_gap_px: f64) bool {
    if ((a.before == null) != (b.before == null) or (a.after == null) != (b.after == null)) return false;
    if (a.before != null and a.after != null) return false;
    const p = a.before orelse a.after orelse return false;
    const q = b.before orelse b.after orelse return false;
    const image = if (a.before != null) pair.before else pair.after;
    const shared = @min(p.right(), q.right()) - @max(p.x, q.x);
    if (shared < stack_overlap * @min(p.width, q.width)) return false;
    const upper, const lower = if (p.y <= q.y) .{ p, q } else .{ q, p };
    const gap_px = lower.y - upper.bottom();
    if (gap_px > max_gap_px) return false;
    if (gap_px <= 0) return true;
    // The collector has already bounded these whole pixel boxes to their image.
    const left: usize = bounds.deviceIndex(@min(p.x, q.x));
    const right: usize = bounds.deviceIndex(@max(p.right(), q.right()));
    // Edge coverage can finish one row beyond the component bounds.
    const first: usize = bounds.deviceIndex(upper.bottom() + 1);
    const end: usize = bounds.deviceIndex(@max(upper.bottom() + 1, lower.y - 1));
    for (first..end) |y| {
        const row = image.row(y)[left..right];
        for (row[1..]) |p_ink| {
            for (0..3) |c| {
                if (@abs(@as(i16, p_ink[c]) - @as(i16, row[0][c])) > blank_tolerance) return false;
            }
        }
    }
    return true;
}

noinline fn shiftedSideways(a: Region, b: Region, pair: value.Pair) bool {
    const p = a.before orelse return false;
    const q = b.before orelse return false;
    const pa = a.after orelse return false;
    const qa = b.after orelse return false;
    if (@abs(p.y - q.y) > 1 or @abs(p.bottom() - q.bottom()) > 1 or p.y != pa.y or q.y != qa.y) return false;
    // The collector has already bounded these whole pixel boxes to their image.
    const left: usize = bounds.deviceIndex(@min(p.x, q.x));
    const right: usize = bounds.deviceIndex(@min(@max(p.right(), q.right()), @as(f64, @floatFromInt(pair.common().width))));
    const top: usize = bounds.deviceIndex(@min(p.y, q.y));
    const height: usize = bounds.deviceIndex(@max(p.bottom(), q.bottom()) - @as(f64, @floatFromInt(top)));
    if (right <= left + 2 or height == 0 or top + height > pair.common().height) return false;
    const reach: usize = bounds.deviceIndex(@min(max_sideways_shift_px, @max(p.width, q.width)));
    const count: usize = @min(shift_samples, height);
    for (1..reach + 1) |distance| {
        for ([_]bool{ false, true }) |rightward| {
            const start = if (rightward) @max(left, distance) else left;
            const end = if (rightward) right else @min(right, pair.before.width -| distance);
            if (start >= end) continue;
            const from = if (rightward) left -| distance else left + distance;
            const stride: usize = 1 + (end - start - 1) / shift_columns;
            const middle = shiftEvidence(pair.before.row(top + height / 2), pair.after.row(top + height / 2), start, end, from, stride);
            if (2 * middle.explained < middle.changed or middle.same == 0) continue;
            var seen: usize = 0;
            var same: usize = 0;
            var changed: usize = 0;
            var explained: usize = 0;
            for (0..count) |i| {
                const y = top + (2 * i + 1) * height / (2 * count);
                const row = shiftEvidence(pair.before.row(y), pair.after.row(y), start, end, from, stride);
                seen += 1 + (end - start - 1) / stride;
                same += row.same;
                changed += row.changed;
                explained += row.explained;
            }
            if (changed >= shift_min_pixels and percent_scale * explained >= sideways_explained_percent * changed and percent_scale * same >= sideways_agreement_percent * seen) return true;
        }
    }
    return false;
}

noinline fn shiftEvidence(old: []const value.Pixel, new: []const value.Pixel, start: usize, end: usize, from: usize, stride: usize) struct { changed: usize, explained: usize, same: usize } {
    const original = old[start..end];
    const shifted = old[from..][0..original.len];
    const current = new[start..end];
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
    const width = 55;
    const height = 52;
    const paper: value.Pixel = @splat(255);
    const ink: value.Pixel = .{ 80, 90, 140, 255 };
    var pixels: [width * height]value.Pixel = @splat(paper);
    for (4..12) |y| @memset(pixels[y * width + 4 ..][0..36], ink);
    for (29..44) |y| @memset(pixels[y * width + 6 ..][0..36], ink);
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const parts = [_]candidate.Candidate{
        .{ .region = .{ .after = Box.fromPixels(4, 4, 36, 8) }, .pixels = 288 },
        .{ .region = .{ .after = Box.fromPixels(6, 29, 36, 15) }, .pixels = 540 },
    };
    var boxes = parts;
    var pass = Pass.init(.{ .before = image, .after = image }, .one, &.{});
    try std.testing.expectEqual(@as(usize, 1), apply(&pass, &boxes, boxes.len));
    boxes = parts;
    pixels[20 * width + 20] = ink;
    try std.testing.expectEqual(@as(usize, 2), apply(&pass, &boxes, boxes.len));
}

test {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const moves = @import("../moves.zig");
    const before, const after = try canvas.compactCardEdits();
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
        .x = 160,
        .width = 24,
    }};
    var pass = Pass.init(.{ .before = before.view, .after = after.view }, .one, &row_moves);
    const len = apply(&pass, &candidates, candidates.len);
    var edits: [candidates.len]value.Region = undefined;
    for (edits[0..len], candidates[0..len]) |*edit, entry| edit.* = entry.region;
    try std.testing.expectEqual(@as(usize, 1), moves.keepMoves(&row_moves, edits[0..len], .one, pass.padding_px, moves.scrollLimit(.one, std.math.inf(f64))));
}

test {
    std.testing.refAllDecls(@This());
}
