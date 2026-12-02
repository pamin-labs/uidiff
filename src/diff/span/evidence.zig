//! The evidence one comparison gathers across the changed span.
const std = @import("std");
const value = @import("../../value.zig");
const regions = @import("../regions.zig");
const Allocator = std.mem.Allocator;
const Collector = regions.Collector;

/// What one comparison gathers across its column groups: the candidate boxes,
/// the moves alignment supports and the content scrolled into view. The three
/// are kept, or dropped, together.
pub const Evidence = struct {
    /// The candidate boxes, over storage the evidence owns.
    collector: Collector,
    moves: std.ArrayList(value.Move) = .empty,
    revealed: std.ArrayList(value.Revealed) = .empty,

    /// What `restore` returns the evidence to: the collector's header, taken
    /// while nothing has been gathered.
    pub const Snapshot = struct { collector: Collector };

    /// Allocates storage for capacity candidate boxes and starts collecting
    /// over the validated image sizes, as `Collector.init` asserts. Caller
    /// frees the result with deinit.
    pub fn init(allocator: Allocator, capacity: usize, before: value.Size, after: value.Size, gap_px: f64, max_gap_px: f64) Allocator.Error!Evidence {
        // The collector reads only the boxes it has stored.
        const storage = try value.allocUnfilled(regions.Candidate, allocator, capacity);
        return .{ .collector = Collector.init(storage, before, after, gap_px, max_gap_px) };
    }

    /// Releases the candidate storage, moves and revealed content.
    pub fn deinit(self: *Evidence, allocator: Allocator) void {
        self.revealed.deinit(allocator);
        self.moves.deinit(allocator);
        value.freeUnfilled(regions.Candidate, allocator, self.collector.boxes);
        self.* = undefined;
    }

    /// Records the empty evidence for a later restore. Asserts nothing has
    /// been gathered: the collector merges stored boxes in place, so its
    /// header restores only a collection that held none.
    pub fn snapshot(self: Evidence) Snapshot {
        std.debug.assert(self.collector.count == 0);
        std.debug.assert(self.moves.items.len == 0);
        std.debug.assert(self.revealed.items.len == 0);
        return .{ .collector = self.collector };
    }

    /// Drops everything gathered since the snapshot, keeping the capacity.
    pub fn restore(self: *Evidence, saved: Snapshot) void {
        self.collector = saved.collector;
        self.moves.clearRetainingCapacity();
        self.revealed.clearRetainingCapacity();
    }
};

test "restore drops what was gathered since the snapshot" {
    const allocator = std.testing.allocator;
    const size: value.Size = .{ .width = 8, .height = 8 };
    var evidence: Evidence = try .init(allocator, 4, size, size, 0, 8);
    defer evidence.deinit(allocator);
    const saved = evidence.snapshot();
    evidence.collector.addSide(.after, value.Box.fromPixels(0, 0, 8, 8));
    try evidence.moves.append(allocator, std.mem.zeroes(value.Move));
    try evidence.revealed.append(allocator, std.mem.zeroes(value.Revealed));
    evidence.restore(saved);
    try std.testing.expectEqual(@as(usize, 0), evidence.collector.count);
    try std.testing.expectEqual(@as(usize, 0), evidence.moves.items.len);
    try std.testing.expectEqual(@as(usize, 0), evidence.revealed.items.len);
    _ = evidence.snapshot();
}

test {
    std.testing.refAllDecls(@This());
}
