//! Orders, numbers and pads the finalized regions.

const std = @import("std");
const value = @import("../../value.zig");
const Size = value.Size;
const Sizes = value.Sizes;
const Box = value.Box;
const Region = value.Region;

/// Sorts by the before box when present, then assigns numbers and pads each
/// box by padding_px device pixels, clipped to its image.
pub fn number(output: []Region, sizes: Sizes, padding_px: f64) void {
    // The collector caps output at max_regions. Stable insertion sort keeps
    // the ordering rule without linking a general-purpose sort into the CLI.
    std.sort.insertion(Region, output, {}, lessThan);
    for (output, 1..) |*region, ordinal| {
        region.number = ordinal;
        if (region.before) |box| region.before = pad(box, sizes.get(.before), padding_px);
        if (region.after) |box| region.after = pad(box, sizes.get(.after), padding_px);
    }
}

fn lessThan(_: void, a: Region, b: Region) bool {
    // Collected regions always contain a box. Defaults make this total for plain values.
    const empty: Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    const box_a = a.before orelse a.after orelse empty;
    const box_b = b.before orelse b.after orelse empty;
    return box_a.y < box_b.y or (box_a.y == box_b.y and box_a.x < box_b.x);
}

fn pad(self: Box, size: Size, space: f64) Box {
    const x = @max(0, @floor(self.x - space));
    const y = @max(0, @floor(self.y - space));
    return .{
        .x = x,
        .y = y,
        .width = @min(@as(f64, @floatFromInt(size.width)), @ceil(self.right() + space)) - x,
        .height = @min(@as(f64, @floatFromInt(size.height)), @ceil(self.bottom() + space)) - y,
    };
}

test {
    std.testing.refAllDecls(@This());
}
