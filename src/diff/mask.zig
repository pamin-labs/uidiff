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
/// unchanged and one changed; the fill clears it as it goes.
pub const Mask = struct {
    cells: []Cell,
    /// Columns per row.
    width: usize,
};

/// Scratch reused by every band: one mask cell per pixel and the fill's seeds.
pub const Scratch = struct { cells: []Cell, seeds: []u32 };

/// Walks the cells in one state in index order. Each step searches from the
/// cell after the last one found, so it sees what the caller changes ahead;
/// `skipTo` resumes the search past cells the caller handled itself.
pub const Cells = struct {
    cells: []const Cell,
    state: Cell,
    start: usize = 0,

    /// Returns the index of the next cell in the state, if any.
    pub inline fn next(self: *Cells) ?usize {
        const index = nextCell(self.cells, self.start, self.state) orelse return null;
        self.start = index + 1;
        return index;
    }

    /// Resumes the search at index.
    pub fn skipTo(self: *Cells, index: usize) void {
        self.start = index;
    }
};

/// Finds the next mask state using the standard library's byte search.
pub inline fn nextCell(cells: []const Cell, start: usize, state: Cell) ?usize {
    return std.mem.indexOfScalarPos(u8, std.mem.sliceAsBytes(cells), start, @backingInt(state));
}

/// Bounds every changed cell of the mask, in mask coordinates, or returns
/// null when fewer than `minimum` cells changed. Counting stops at `minimum`.
pub fn extent(change_mask: Mask, minimum: usize) ?value.PixelRect {
    var bounds: value.PixelBounds = .empty;
    var count: usize = 0;
    for (0..change_mask.cells.len / change_mask.width) |y| {
        const row = change_mask.cells[y * change_mask.width ..][0..change_mask.width];
        const first = nextCell(row, 0, .changed) orelse continue;
        const last = std.mem.lastIndexOfScalar(u8, std.mem.sliceAsBytes(row[first..]), @backingInt(Cell.changed)) orelse 0;
        bounds.includeRun(first, first + last + 1, y);
        if (count < minimum) count += std.mem.count(u8, std.mem.sliceAsBytes(row[first..][0 .. last + 1]), &.{@backingInt(Cell.changed)});
    }
    if (count < minimum or count == 0) return null;
    return bounds.rect();
}

test "mask extent covers every changed cell once enough changed" {
    const c: Cell = .clear;
    const x: Cell = .changed;
    var cells = [_]Cell{ c, c, c, c, c, x, c, c, c, c, c, x, c, x, c, c };
    const change_mask: Mask = .{ .cells = &cells, .width = 4 };
    try std.testing.expectEqual(value.PixelRect{ .x = 1, .y = 1, .width = 3, .height = 3 }, extent(change_mask, 3).?);
    try std.testing.expectEqual(@as(?value.PixelRect, null), extent(change_mask, 4));
}

test {
    std.testing.refAllDecls(@This());
}
