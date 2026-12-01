//! Pairs cards that reflow horizontally in a grid.

const std = @import("std");
const candidate = @import("../candidate.zig");
const bounds = @import("bounds.zig");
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
    var top = first.y;
    var bottom = first.bottom();
    for (row, 0..) |slot, index| {
        if (slot.x != first.x + pitch * @as(f64, @floatFromInt(index)) or slot.width != first.width or
            slot.height < min_extent or @abs(slot.y - first.y) > slack or @abs(slot.bottom() - first.bottom()) > slack) return;
        top = @min(top, slot.y);
        bottom = @max(bottom, slot.bottom());
    }
    const before_to_left = shiftedGrid(pair, row, bounds.deviceIndex(top), bounds.deviceIndex(bottom));
    if (!before_to_left and !shiftedGrid(value.reversePair(pair), row, bounds.deviceIndex(top), bounds.deviceIndex(bottom))) return;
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

fn shiftedGrid(pair: value.Pair, slots: []const Box, top: usize, bottom: usize) bool {
    const width: usize = bounds.deviceIndex(slots[0].width);
    const last: usize = bounds.deviceIndex(slots[slots.len - 1].x);
    const background = pair.after.row(top)[last];
    for (top..bottom) |y| {
        for (pair.after.rowRun(y, .{ .x = last, .width = width })) |p| if (!value.samePixel(p, background)) return false;
    }
    for (slots[1..], slots[0 .. slots.len - 1]) |before_slot, after_slot| {
        const source: usize = bounds.deviceIndex(before_slot.x);
        const target: usize = bounds.deviceIndex(after_slot.x);
        for (top..bottom) |y| {
            if (!pixel.sameRun(pair.before.rowRun(y, .{ .x = source, .width = width }), pair.after.rowRun(y, .{ .x = target, .width = width }))) return false;
        }
    }
    return true;
}

test {
    std.testing.refAllDecls(@This());
}
