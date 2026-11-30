//! The buffers one comparison of the changed span reuses.
const std = @import("std");
const value = @import("../../value.zig");
const mask = @import("../mask.zig");
const regions = @import("../regions.zig");
const rows = @import("../rows.zig");
const Allocator = std.mem.Allocator;

const Scratch = mask.Scratch;

/// Buffers one comparison reuses across its column groups: the band mask,
/// the fill's seeds, the pruned bands and the alignment's workspace.
pub const CompareBuffers = struct {
    mask: []mask.Cell = &.{},
    seeds: []u32 = &.{},
    changes: []rows.Band = &.{},
    alignment: rows.Workspace = .{},

    /// Releases every buffer.
    pub fn deinit(self: *CompareBuffers, allocator: Allocator) void {
        self.alignment.deinit(allocator);
        value.freeUnfilled(rows.Band, allocator, self.changes);
        value.freeUnfilled(u32, allocator, self.seeds);
        value.freeUnfilled(mask.Cell, allocator, self.mask);
    }

    /// Grows the mask to area cells and the seeds to the fill's need, and
    /// lends both for one span. The cells are unfilled.
    pub fn prepare(self: *CompareBuffers, allocator: Allocator, area: usize) Allocator.Error!Scratch {
        const seed_rows = @max(1, @min(regions.max_fill_seeds, area));
        if (area > self.mask.len) {
            // Remapping lets the allocator reuse the storage. If it cannot,
            // release the old mask first because detect.writeMask overwrites every cell.
            self.mask = allocator.remap(self.mask, area) orelse grow: {
                value.freeUnfilled(mask.Cell, allocator, self.mask);
                self.mask = &.{};
                break :grow try value.allocUnfilled(mask.Cell, allocator, area);
            };
        }
        const seeds = try value.reserveUnfilled(u32, allocator, &self.seeds, seed_rows);
        return .{ .cells = self.mask[0..area], .seeds = seeds };
    }
};

test "mask growth avoids having both sizes live on a remapping allocator" {
    const small_area = 11;
    const large_area = 31;
    var storage: [512]u8 align(@alignOf(u32)) = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    var counting: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
    const allocator = counting.allocator();
    var buffers: CompareBuffers = .{};
    {
        defer buffers.deinit(allocator);
        // Reserve the seeds first so the mask is eligible for in-place growth.
        _ = try value.reserveUnfilled(u32, allocator, &buffers.seeds, large_area);
        const small = try buffers.prepare(allocator, small_area);
        @memset(small.cells, .clear);
        const large = try buffers.prepare(allocator, large_area);
        try std.testing.expectEqual(large_area, large.cells.len);
        try std.testing.expectEqual(@as(usize, 0), counting.freed_bytes);
        // No frees occurred, so total allocated bytes is the peak live count.
        const peak = large_area * (@sizeOf(u32) + @sizeOf(mask.Cell));
        try std.testing.expectEqual(peak, counting.allocated_bytes);
    }
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
}

test "mask growth releases the old mask if remapping and allocation fail" {
    const small_area = 11;
    const large_area = 31;
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{
        .fail_index = 2,
        .resize_fail_index = 0,
    });
    const allocator = counting.allocator();
    var buffers: CompareBuffers = .{};
    defer buffers.deinit(allocator);
    _ = try buffers.prepare(allocator, small_area);
    try std.testing.expectError(error.OutOfMemory, buffers.prepare(allocator, large_area));
    try std.testing.expectEqual(@as(usize, 0), buffers.mask.len);
    try std.testing.expectEqual(small_area * @sizeOf(mask.Cell), counting.freed_bytes);
}

test {
    std.testing.refAllDecls(@This());
}
