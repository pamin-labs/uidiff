//! Recognizes tab indicator and label transfers.

const std = @import("std");
const candidate = @import("../candidate.zig");
const device = @import("device.zig");
const Pass = @import("pass.zig").Pass;
const scrim = @import("scrim.zig");
const value = @import("../../../value.zig");
const Box = value.Box;
const Image = value.Image;

const tab_parts = 3;

const tab_indicator_height = value.CssPx.init(6);

const tab_label_gap = value.CssPx.init(16);

/// Joins a tab indicator transfer with its reciprocal label restyling.
/// Applies to exactly three candidates, each the same box on both sides.
/// Asserts count is within storage.
pub fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    const boxes = storage[0..count];
    const pair, const scale = .{ pass.pair, pass.scale };
    if (boxes.len != tab_parts) return boxes.len;
    var stationary: [value.max_regions]Box = undefined;
    const parts = candidate.stationaryBoxes(boxes, &stationary) orelse return boxes.len;
    std.sort.insertion(Box, parts, {}, boxAbove);
    const label, const first, const last = parts[0..tab_parts].*;
    const a, const b = if (first.x < last.x) .{ first, last } else .{ last, first };
    if (label.height > pass.line_height_px or a.y != b.y or a.height != b.height or
        a.height > scale.toDevice(tab_indicator_height) or a.y < label.bottom() or
        a.y - label.bottom() > scale.toDevice(tab_label_gap) or a.right() >= b.x) return boxes.len;
    const background = indicatorTransfer(pair, a, b) orelse return boxes.len;
    if (!labelTransfer(pair, label, a, b, background)) return boxes.len;
    return candidate.collapse(boxes, Box.unite(Box.unite(a, b), label).?);
}

fn boxAbove(_: void, a: Box, b: Box) bool {
    return a.y < b.y;
}

fn indicatorTransfer(pair: value.Pair, a: Box, b: Box) ?value.Pixel {
    const ax: usize = device.index(a.x + a.width / 2);
    const bx: usize = device.index(b.x + b.width / 2);
    const y: usize = device.index(a.y + a.height / 2);
    const old_indicator = pair.before.row(y)[ax];
    const new_indicator = pair.after.row(y)[ax];
    if (value.samePixel(old_indicator, new_indicator) or !value.samePixel(old_indicator, pair.after.row(y)[bx]) or
        !value.samePixel(new_indicator, pair.before.row(y)[bx])) return null;
    const gap: usize = device.index((a.right() + b.x) / 2);
    const background = pair.before.row(y)[gap];
    if (!value.samePixel(background, pair.after.row(y)[gap]) or
        (!value.samePixel(background, old_indicator) and !value.samePixel(background, new_indicator))) return null;
    return background;
}

fn labelTransfer(pair: value.Pair, label: Box, a: Box, b: Box, background: value.Pixel) bool {
    const old_a = labelInk(pair.before, label, a, background);
    const new_a = labelInk(pair.after, label, a, background);
    if (value.samePixel(old_a, new_a) or value.samePixel(old_a, background) or value.samePixel(new_a, background)) return false;
    return value.samePixel(old_a, labelInk(pair.after, label, b, background)) and
        value.samePixel(new_a, labelInk(pair.before, label, b, background));
}

fn labelInk(image: Image, label: Box, indicator: Box, background: value.Pixel) value.Pixel {
    const label_area = device.wholePixels(label);
    const x, const right = value.extentsIntersect(
        value.Axis.column.extent(device.wholePixels(indicator)),
        value.Axis.column.extent(label_area),
    ) orelse return background;
    var ink = background;
    var contrast: f32 = 0;
    const columns: value.ColumnRange = .{ .x = x, .width = right - x };
    for (label_area.y..label_area.bottom()) |y| {
        for (image.rowRun(y, columns)) |p| {
            const distance = scrim.toneDistance(p, background);
            if (distance > contrast) {
                contrast = distance;
                ink = p;
            }
        }
    }
    return ink;
}

test {
    std.testing.refAllDecls(@This());
}
