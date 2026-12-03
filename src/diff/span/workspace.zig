//! The workspace one comparison of the changed span reuses.
const std = @import("std");
const value = @import("../../value.zig");
const mask = @import("../mask.zig");
const regions = @import("../regions.zig");
const rows = @import("../rows.zig");
const Allocator = std.mem.Allocator;
const Scope = @import("../scope.zig").Scope;

const Scratch = mask.Scratch;

/// The workspace one comparison owns and reuses across its column groups: the
/// row keys and bands alignment writes, the band mask, the fill's seeds, the
/// pruned bands and the alignment's own workspace.
pub const Workspace = struct {
    /// Both images' row keys, before's rows first, then as many filtered keys,
    /// in one allocation. Alignment writes each key before reading it.
    keys: []u64 = &.{},
    /// The bands alignment writes: one more than the rows of both images.
    bands: []rows.Band = &.{},
    /// One change mask cell per pixel of the largest band so far.
    mask: []mask.Cell = &.{},
    /// The fill's seeds.
    seeds: []u32 = &.{},
    /// The bands left to compare once the matched ones are pruned.
    changes: []rows.Band = &.{},
    /// The alignment's search buffers, released before the bands are compared.
    alignment: rows.Workspace = .{},

    /// Allocates the row keys and bands for the pair's rows; the other buffers
    /// grow as the spans need them. Caller frees the result with deinit.
    pub fn init(allocator: Allocator, pair: value.Pair) Allocator.Error!Workspace {
        const row_count = pair.before.height + pair.after.height;
        // rows.alignScope writes each row key and filtered key before reading
        // it, and the band builder writes each band it returns.
        const keys = try value.allocUnfilled(u64, allocator, 2 * row_count);
        errdefer value.freeUnfilled(u64, allocator, keys);
        return .{ .keys = keys, .bands = try value.allocUnfilled(rows.Band, allocator, row_count + 1) };
    }

    /// Releases every buffer.
    pub fn deinit(self: *Workspace, allocator: Allocator) void {
        self.alignment.deinit(allocator);
        value.freeUnfilled(rows.Band, allocator, self.changes);
        value.freeUnfilled(u32, allocator, self.seeds);
        value.freeUnfilled(mask.Cell, allocator, self.mask);
        value.freeUnfilled(rows.Band, allocator, self.bands);
        value.freeUnfilled(u64, allocator, self.keys);
        self.* = undefined;
    }

    /// Borrows both images' row keys, before's rows first.
    pub fn rowKeys(self: Workspace) []u64 {
        // init allocates the keys as two halves of row_count.
        return self.keys[0..@divExact(self.keys.len, 2)];
    }

    /// Hashes the scope's span into the row keys and aligns them into the
    /// bands, or returns null for positional comparison. The result borrows
    /// the keys and bands. Asserts the workspace was sized for the scope's pair.
    pub fn alignScope(self: *Workspace, allocator: Allocator, scope: Scope) Allocator.Error!?rows.Aligned {
        const keys = self.rowKeys();
        const before_height = scope.pair.before.height;
        std.debug.assert(keys.len == before_height + scope.pair.after.height);
        return rows.alignScope(allocator, scope, keys[0..before_height], keys[before_height..], self.bands, self.keys[keys.len..], &self.alignment);
    }

    /// Releases the alignment's search buffers, keeping the row keys and bands
    /// an alignment result borrows.
    pub fn releaseAlignment(self: *Workspace, allocator: Allocator) void {
        self.alignment.deinit(allocator);
        self.alignment = .{};
    }

    /// Grows the pruned bands to count and lends them, unfilled.
    pub fn reserveChanges(self: *Workspace, allocator: Allocator, count: usize) Allocator.Error![]rows.Band {
        return value.reserveUnfilled(rows.Band, allocator, &self.changes, count);
    }

    /// Grows the mask to area cells and the seeds to the fill's need, and
    /// lends both for one span. The cells are unfilled.
    pub fn prepare(self: *Workspace, allocator: Allocator, area: usize) Allocator.Error!Scratch {
        const seed_count = @max(1, @min(regions.max_fill_seeds, area));
        if (area > self.mask.len) {
            // Remapping lets the allocator reuse the storage. If it cannot,
            // release the old mask first because detect.writeMask overwrites every cell.
            self.mask = allocator.remap(self.mask, area) orelse grow: {
                value.freeUnfilled(mask.Cell, allocator, self.mask);
                self.mask = &.{};
                break :grow try value.allocUnfilled(mask.Cell, allocator, area);
            };
        }
        const seeds = try value.reserveUnfilled(u32, allocator, &self.seeds, seed_count);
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
    var workspace: Workspace = .{};
    {
        defer workspace.deinit(allocator);
        // Reserve the seeds first so the mask is eligible for in-place growth.
        _ = try value.reserveUnfilled(u32, allocator, &workspace.seeds, large_area);
        const small = try workspace.prepare(allocator, small_area);
        @memset(small.cells, .clear);
        const large = try workspace.prepare(allocator, large_area);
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
    var workspace: Workspace = .{};
    defer workspace.deinit(allocator);
    _ = try workspace.prepare(allocator, small_area);
    try std.testing.expectError(error.OutOfMemory, workspace.prepare(allocator, large_area));
    try std.testing.expectEqual(@as(usize, 0), workspace.mask.len);
    try std.testing.expectEqual(small_area * @sizeOf(mask.Cell), counting.freed_bytes);
}

test {
    std.testing.refAllDecls(@This());
}
