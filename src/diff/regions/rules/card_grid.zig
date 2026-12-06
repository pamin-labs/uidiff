//! Pairs cards that reflow horizontally in a grid.

const std = @import("std");
const candidate = @import("../candidate.zig");
const device = @import("device.zig");
const Pass = @import("pass.zig").Pass;
const value = @import("../../../value.zig");
const pixel = @import("../../pixel.zig");
const Box = value.Box;

const min_grid_slots = 3;

const max_grid_slots = 4;

const min_grid_card_extent = value.CssPx.init(32);

const max_grid_gutter = value.CssPx.init(48);

/// Pairs horizontally reflowed cards and leaves the unmatched card one-sided.
/// Applies when no move is retained over three or four candidates, each the
/// same box on both sides. Asserts count is within storage.
pub fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    if (pass.moves.len == 0) pairCardGrid(storage[0..count], pass);
    return count;
}

fn pairCardGrid(boxes: []candidate.Candidate, pass: *const Pass) void {
    const pair, const scale = .{ pass.pair, pass.scale };
    if (boxes.len < min_grid_slots or boxes.len > max_grid_slots) return;
    var slots: [value.max_regions]Box = undefined;
    const row = candidate.stationaryBoxes(boxes, &slots) orelse return;
    std.sort.insertion(Box, row, {}, boxLeftOf);
    const first = row[0];
    const pitch = row[1].x - first.x;
    const gutter = pitch - first.width;
    const min_extent = scale.toDevice(min_grid_card_extent);
    if (gutter <= 0 or gutter > scale.toDevice(max_grid_gutter) or first.width < min_extent) return;
    const slack = pass.padding_px;
    var slots_union = first;
    for (row, 0..) |slot, index| {
        if (slot.x != first.x + pitch * @as(f64, @floatFromInt(index)) or slot.width != first.width or
            slot.height < min_extent or @abs(slot.y - first.y) > slack or @abs(slot.bottom() - first.bottom()) > slack) return;
        slots_union = Box.unite(slots_union, slot).?;
    }
    // Collector boxes are whole pixels, so their union converts exactly.
    const slots_area = device.wholePixels(slots_union);
    const before_to_left = shiftedGrid(pair, row, slots_area.y, slots_area.bottom());
    if (!before_to_left and !shiftedGrid(value.reversePair(pair), row, slots_area.y, slots_area.bottom())) return;
    // Each translated slot has an exact counterpart. The only unpaired
    // slot is the card at the start of the row, in either direction.
    boxes[0].region = if (before_to_left) .{ .before = first } else .{ .after = first };
    for (boxes[1..], row[1..], row[0 .. row.len - 1]) |*entry, source, target| {
        entry.region = if (before_to_left) .{ .before = source, .after = target } else .{ .before = target, .after = source };
    }
}

fn boxLeftOf(_: void, a: Box, b: Box) bool {
    return a.x < b.x;
}

fn shiftedGrid(pair: value.Pair, slots: []const Box, first: usize, end: usize) bool {
    // The caller passes nonempty whole-pixel slots of one width, so the band
    // holds a row and a column, and source and target columns are equally
    // wide.
    const last = pixel.columnsOf(device.wholePixels(slots[slots.len - 1]));
    const height = end - first;
    if (!pixel.blankBand(pair.after, first, height, last)) return false;
    for (slots[1..], slots[0 .. slots.len - 1]) |before_slot, after_slot| {
        const source = device.wholePixels(before_slot);
        const target = device.wholePixels(after_slot);
        if (!pixel.sameBand(
            pair,
            .{ .x = source.x, .y = first, .width = source.width, .height = height },
            .{ .x = target.x, .y = first, .width = target.width, .height = height },
        )) return false;
    }
    return true;
}

test {
    std.testing.refAllDecls(@This());
}
