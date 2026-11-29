//! Change mask storage and byte search.
const std = @import("std");
const value = @import("../value.zig");

/// The one-byte state of a pixel in a change mask.
pub const Cell = enum(u8) {
    clear,
    changed,
    queued,
    needs_support,
};

/// A change mask over a band: one byte per pixel, row-major. Zero is
/// unchanged and one changed; grouping clears it as it goes.
pub const Mask = struct {
    cells: []Cell,
    /// Columns per row.
    width: usize,
};

/// Scratch reused by every band: one mask cell per pixel and the fill's seeds.
pub const Scratch = struct { cells: []Cell, seeds: []u32 };

/// Finds the next mask state using the standard library's byte search.
pub inline fn nextCell(cells: []const Cell, start: usize, state: Cell) ?usize {
    return std.mem.indexOfScalarPos(u8, std.mem.sliceAsBytes(cells), start, @backingInt(state));
}

/// Bounds every changed cell of the mask, in mask coordinates, or returns
/// null when fewer than `minimum` cells changed. Counting stops at `minimum`.
pub fn extent(cells: Mask, minimum: usize) ?value.PixelRect {
    var left = cells.width;
    var right: usize = 0;
    var top = cells.cells.len / cells.width;
    var bottom: usize = 0;
    var count: usize = 0;
    for (0..top) |y| {
        const row = cells.cells[y * cells.width ..][0..cells.width];
        const first = nextCell(row, 0, .changed) orelse continue;
        const last = std.mem.lastIndexOfScalar(u8, std.mem.sliceAsBytes(row[first..]), @backingInt(Cell.changed)) orelse 0;
        left = @min(left, first);
        right = @max(right, first + last + 1);
        top = @min(top, y);
        bottom = y + 1;
        if (count < minimum) count += std.mem.count(u8, std.mem.sliceAsBytes(row[first..][0 .. last + 1]), &.{@backingInt(Cell.changed)});
    }
    if (count < minimum or count == 0) return null;
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

test "mask extent covers every changed cell once enough changed" {
    const c: Cell = .clear;
    const x: Cell = .changed;
    var cells = [_]Cell{ c, c, c, c, c, x, c, c, c, c, c, x, c, x, c, c };
    const found: Mask = .{ .cells = &cells, .width = 4 };
    try std.testing.expectEqual(value.PixelRect{ .x = 1, .y = 1, .width = 3, .height = 3 }, extent(found, 3).?);
    try std.testing.expectEqual(@as(?value.PixelRect, null), extent(found, 4));
}

test {
    std.testing.refAllDecls(@This());
}
