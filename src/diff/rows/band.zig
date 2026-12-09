//! Matched rows, comparison bands, and alignment bounds.

const std = @import("std");
const value = @import("../../value.zig");

/// A pair of row ranges, with any surplus treated as one-sided.
pub const Band = struct {
    before: usize,
    after: usize,
    removed: usize,
    inserted: usize,
    /// A run paired by equal row keys, which the comparison confirms by its
    /// bytes, or a background row on the band's side for a spacing run or
    /// revealed content. A replacement pairs equal row counts: removed == inserted.
    mode: union(enum) { regular, hash_match, replacement, spacing: usize, element, revealed: usize } = .regular,

    /// Gives the band's first row and row count on one side.
    pub fn rows(self: Band, side: value.Side) value.RowRange {
        return switch (side) {
            .before => .{ .y = self.before, .height = self.removed },
            .after => .{ .y = self.after, .height = self.inserted },
        };
    }

    /// Gives the band from a cursor at before_y and after_y up to the
    /// exclusive ends on each side, which may differ in length. Asserts
    /// neither end is above its cursor.
    pub fn between(before_y: usize, after_y: usize, before_end: usize, after_end: usize) Band {
        std.debug.assert(before_y <= before_end);
        std.debug.assert(after_y <= after_end);
        return .{ .before = before_y, .after = after_y, .removed = before_end - before_y, .inserted = after_end - after_y };
    }

    /// Gives the rows the band pairs: as many as both sides hold. The rest of
    /// the longer side is its surplus.
    pub fn paired(self: Band) usize {
        return @min(self.removed, self.inserted);
    }

    /// Gives the side that holds the band's surplus: the side with more
    /// rows, or before when both sides hold as many.
    pub fn surplusSide(self: Band) value.Side {
        return if (self.inserted > self.removed) .after else .before;
    }

    /// Reports whether next starts, on both sides, at the row where this
    /// band ends.
    pub fn abuts(self: Band, next: Band) bool {
        return next.before == self.rows(.before).end() and next.after == self.rows(.after).end();
    }
};

/// The source pixels available to refine hash-based row alignment.
pub const Sample = struct {
    pair: value.Pair,
    columns: value.ColumnRange,
};

/// The alignment's bounds for identifying small scrolls and replacements,
/// and the sample whose pixels every refinement reads.
pub const Bounds = struct {
    /// The largest shift treated as a short scroll.
    scroll_px: usize,
    /// The rows within which a change counts as a local replacement.
    replacement_rows: usize,
    /// Whether `rows.alignKeys` found `recolor.narrowPaint` to hold for
    /// `sample.columns`, so unchanged columns beside them are evidence of a
    /// local overwrite; false, the default, treats the edit as wide.
    narrow_edit: bool = false,
    /// The pixels the keys were hashed from. Required: chrome, insertion,
    /// recolor and refinement checks read it. Borrowed for the duration of
    /// the alignment call.
    sample: *const Sample,
};

/// One run of exactly matched row keys.
pub const Match = struct {
    before: usize,
    after: usize,
    height: usize = 1,

    /// Gives the signed displacement of the run: after minus before.
    pub fn displacement(self: Match) isize {
        return value.displacement(self.before, self.after);
    }
};

/// Borrowed row hashes in image order.
pub const Keys = []const u64;

/// Both images' row keys.
pub const KeyPair = struct {
    before: Keys,
    after: Keys,

    /// Returns the row keys of the selected side.
    pub fn get(self: KeyPair, side: value.Side) Keys {
        return switch (side) {
            .before => self.before,
            .after => self.after,
        };
    }
};

/// Bands from row alignment, and the row keys of both images they pair rows by.
pub const Aligned = struct {
    bands: []const Band,
    keys: KeyPair,
};

/// The first row and the exclusive end of a gap on each side.
const GapBounds = struct {
    before_y: usize,
    after_y: usize,
    before_end: usize,
    after_end: usize,
};

/// Appends a non-empty row band into caller-provided storage.
pub fn append(bands: []Band, len: *usize, band: Band) void {
    if (band.removed == 0 and band.inserted == 0) return;
    // Each nonempty band consumes at least one distinct row across the two inputs.
    bands[len.*] = band;
    len.* += 1;
}

/// Gives the rows alignment pairs in order between bands[index - 1] and
/// bands[index], where the images' edges stand in for the bands past either
/// end of the list. It pairs as many rows as both sides hold, so removed ==
/// inserted.
pub fn gapBefore(bands: []const Band, index: usize, before_len: usize, after_len: usize) Band {
    const gap = gapBounds(bands, index, before_len, after_len);
    const height = @min(gap.before_end -| gap.before_y, gap.after_end -| gap.after_y);
    return .{ .before = gap.before_y, .after = gap.after_y, .removed = height, .inserted = height };
}

/// Gives the rows of the same gap that sit at the same index on both sides.
/// It is empty when the gap starts at the same row on both sides, since
/// gapBefore then pairs those rows already.
pub fn stationaryGap(bands: []const Band, index: usize, before_len: usize, after_len: usize) Band {
    const gap = gapBounds(bands, index, before_len, after_len);
    const first_y = @max(gap.before_y, gap.after_y);
    const height = if (gap.before_y == gap.after_y) 0 else @min(gap.before_end, gap.after_end) -| first_y;
    return .{ .before = first_y, .after = first_y, .removed = height, .inserted = height };
}

/// Finds the exclusive end after skipping stationary keys in the supplied range.
pub fn changedEnd(before: Keys, after: Keys, first: usize, limit: usize) usize {
    var end = limit;
    while (end > first and before[end - 1] == after[end - 1]) end -= 1;
    return end;
}

// The rows between bands[index - 1] and bands[index] on each side, with the
// images' edges past either end of the list.
fn gapBounds(bands: []const Band, index: usize, before_len: usize, after_len: usize) GapBounds {
    return .{
        .before_y = if (index == 0) 0 else bands[index - 1].rows(.before).end(),
        .after_y = if (index == 0) 0 else bands[index - 1].rows(.after).end(),
        .before_end = if (index == bands.len) before_len else bands[index].before,
        .after_end = if (index == bands.len) after_len else bands[index].after,
    };
}

test "the gap before a band pairs as many rows as both sides hold" {
    const bands = [_]Band{
        .{ .before = 2, .after = 2, .removed = 3, .inserted = 3 },
        .{ .before = 9, .after = 6, .removed = 0, .inserted = 4 },
    };
    try std.testing.expectEqual(Band{ .before = 0, .after = 0, .removed = 2, .inserted = 2 }, gapBefore(&bands, 0, 20, 20));
    try std.testing.expectEqual(Band{ .before = 5, .after = 5, .removed = 1, .inserted = 1 }, gapBefore(&bands, 1, 20, 20));
    try std.testing.expectEqual(Band{ .before = 9, .after = 10, .removed = 10, .inserted = 10 }, gapBefore(&bands, 2, 19, 25));
}

test "the stationary gap holds the rows at the same index on both sides" {
    const bands = [_]Band{
        .{ .before = 2, .after = 2, .removed = 3, .inserted = 3 },
        .{ .before = 9, .after = 10, .removed = 0, .inserted = 1 },
    };
    try std.testing.expectEqual(@as(usize, 0), stationaryGap(&bands, 0, 20, 20).removed);
    try std.testing.expectEqual(Band{ .before = 11, .after = 11, .removed = 8, .inserted = 8 }, stationaryGap(&bands, 2, 19, 25));
    try std.testing.expectEqual(@as(usize, 0), stationaryGap(&bands, 2, 9, 25).removed);
}

test "the gap of an empty band list spans both images" {
    const gap = gapBefore(&.{}, 0, 5, 3);
    try std.testing.expectEqual(Band{ .before = 0, .after = 0, .removed = 3, .inserted = 3 }, gap);
}

test "trailing equal keys do not consume rows below the search floor" {
    const before = [_]u64{ 2, 4, 6, 8 };
    const after = [_]u64{ 3, 4, 6, 8 };
    try std.testing.expectEqual(@as(usize, 1), changedEnd(&before, &after, 0, 4));
    try std.testing.expectEqual(@as(usize, 2), changedEnd(&before, &after, 2, 4));
    try std.testing.expectEqual(@as(usize, 4), changedEnd(&before, &after, 4, 4));
}

test "a band between two cursors runs to each side's own end" {
    const gap: Band = .between(3, 5, 10, 8);
    try std.testing.expectEqual(value.RowRange{ .y = 3, .height = 7 }, gap.rows(.before));
    try std.testing.expectEqual(value.RowRange{ .y = 5, .height = 3 }, gap.rows(.after));
}

test "a band pairs as many rows as both sides hold" {
    try std.testing.expectEqual(@as(usize, 3), (Band{ .before = 0, .after = 0, .removed = 3, .inserted = 5 }).paired());
    try std.testing.expectEqual(@as(usize, 2), (Band{ .before = 0, .after = 0, .removed = 4, .inserted = 2 }).paired());
    try std.testing.expectEqual(@as(usize, 0), (Band{ .before = 0, .after = 0, .removed = 0, .inserted = 7 }).paired());
}

test "a band's surplus is on the side with more rows" {
    try std.testing.expectEqual(value.Side.after, (Band{ .before = 0, .after = 0, .removed = 3, .inserted = 5 }).surplusSide());
    try std.testing.expectEqual(value.Side.before, (Band{ .before = 0, .after = 0, .removed = 4, .inserted = 0 }).surplusSide());
    try std.testing.expectEqual(value.Side.before, (Band{ .before = 0, .after = 0, .removed = 2, .inserted = 2 }).surplusSide());
}

test "a band abuts the next only where it ends on both sides" {
    const band: Band = .{ .before = 2, .after = 5, .removed = 3, .inserted = 1 };
    try std.testing.expect(band.abuts(.{ .before = 5, .after = 6, .removed = 1, .inserted = 1 }));
    try std.testing.expect(!band.abuts(.{ .before = 5, .after = 7, .removed = 1, .inserted = 1 }));
    try std.testing.expect(!band.abuts(.{ .before = 4, .after = 6, .removed = 1, .inserted = 1 }));
}

test {
    std.testing.refAllDecls(@This());
}
