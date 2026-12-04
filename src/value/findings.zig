//! What a comparison found: numbered regions, moves and revealed content,
//! with the checks a caller-built value passes.
const std = @import("std");
const geometry = @import("geometry.zig");
const Box = geometry.Box;
const Size = geometry.Size;
const max_extent = geometry.max_extent;
const PixelRect = geometry.PixelRect;
const ColumnRange = geometry.ColumnRange;
const RowRange = geometry.RowRange;
const Side = geometry.Side;
const Sizes = geometry.Sizes;
const Scale = @import("scale.zig").Scale;

/// Which side contains the difference. Non-exhaustive, so a later release
/// may add a kind (a moved block, say) without breaking callers; a switch
/// over it handles the three known kinds and `_`.
pub const Kind = enum(u8) { inserted, removed, changed, _ };

/// A block aligned at different vertical positions, within the given columns.
pub const Move = struct {
    /// Aligned rows on the before image.
    before: RowRange,
    /// Aligned rows on the after image.
    after: RowRange,
    /// The source columns shared by both sides.
    columns: ColumnRange,

    /// A move with no rows or columns, unequal heights, no displacement, or
    /// rows or columns outside either image.
    pub const CheckError = error{InvalidMove};

    /// Returns the signed vertical displacement in source pixels, positive
    /// when the block moved down.
    pub fn displacement(self: Move) isize {
        return geometry.displacement(self.before.y, self.after.y);
    }

    /// Returns the absolute vertical displacement in source pixels.
    pub fn shift(self: Move) usize {
        return geometry.shift(self.before.y, self.after.y);
    }

    /// Checks a caller-built move against the per-side image sizes. A
    /// comparison's moves always pass.
    pub fn check(self: Move, sizes: Sizes) CheckError!void {
        if (self.before.height == 0 or self.before.height != self.after.height or self.before.y == self.after.y) return error.InvalidMove;
        const width = @min(sizes.get(.before).width, sizes.get(.after).width);
        if (self.columns.width == 0 or !fitsIn(self.columns.x, self.columns.width, width)) return error.InvalidMove;
        inline for (comptime std.enums.values(Side)) |side| {
            const rows = @field(self, @tagName(side));
            if (!fitsIn(rows.y, rows.height, sizes.get(side).height)) return error.InvalidMove;
        }
    }
};

/// Content a scroll brought into view on the after image. It was on the
/// page before, off screen, so it is not a change region.
pub const Revealed = struct {
    /// The revealed content's bounds on the after image.
    after: PixelRect,

    /// A box that is empty or outside the after image.
    pub const CheckError = error{InvalidRevealed};

    /// Checks caller-built revealed content against the after image's size.
    /// A comparison's revealed content always passes.
    pub fn check(self: Revealed, sizes: Sizes) CheckError!void {
        const size = sizes.get(.after);
        const box = self.after;
        if (box.width == 0 or box.height == 0) return error.InvalidRevealed;
        if (!fitsIn(box.x, box.width, size.width) or !fitsIn(box.y, box.height, size.height)) return error.InvalidRevealed;
    }
};

/// A numbered difference, with one box per affected side.
pub const Region = struct {
    /// One-based position in the comparison's reading order; zero until numbered.
    number: usize = 0,
    /// The box on the before image, or null when the change is only on the after side.
    before: ?Box = null,
    /// The box on the after image, or null when the change is only on the before side.
    after: ?Box = null,

    /// A region without a box, or a box that is fractional, empty or outside
    /// its image; or a region that was never numbered.
    pub const CheckError = error{ InvalidRegionBox, InvalidRegionNumber };

    /// Checks a caller-built region against the per-side image sizes. A
    /// comparison's regions always pass.
    pub fn check(self: Region, sizes: Sizes) CheckError!void {
        if (self.before == null and self.after == null) return error.InvalidRegionBox;
        for (std.enums.values(Side)) |side| {
            const box = self.boxOn(side) orelse continue;
            if (!fits(box, sizes.get(side))) return error.InvalidRegionBox;
        }
        if (self.number == 0) return error.InvalidRegionNumber;
    }

    /// Classifies the region by the sides that hold a box: after only is
    /// inserted, before only is removed, both is changed. A region without
    /// a box is invalid and reads as inserted.
    pub fn kind(self: Region) Kind {
        if (self.before == null) return .inserted;
        if (self.after == null) return .removed;
        return .changed;
    }

    /// Gets this region's rectangle for the requested side, if present.
    pub fn boxOn(self: Region, side: Side) ?Box {
        return switch (side) {
            .before => self.before,
            .after => self.after,
        };
    }
};

/// Borrows what a comparison found: its numbered regions, its moves and the
/// content its scrolls revealed, with the device scale its boxes are in.
pub const Findings = struct {
    regions: []const Region = &.{},
    moves: []const Move = &.{},
    revealed: []const Revealed = &.{},
    /// Device pixels per CSS pixel of the compared images.
    scale: Scale = .one,

    /// A region, move or revealed box, or a scale, that fails its check.
    pub const CheckError = Region.CheckError || Move.CheckError || Revealed.CheckError || Scale.Invalid;

    /// Checks caller-built findings against the per-side image sizes. A
    /// comparison's findings always pass.
    pub fn check(self: Findings, sizes: Sizes) CheckError!void {
        if (!self.scale.isValid()) return error.InvalidScale;
        for (self.regions) |region| try region.check(sizes);
        for (self.moves) |move| try move.check(sizes);
        for (self.revealed) |revealed| try revealed.check(sizes);
    }
};

/// The most regions a comparison reports and a sheet accepts.
pub const max_regions = 8;

/// Returns the side that holds the only box of a one-sided kind, as
/// `Region.kind` classifies it, or null for a changed region.
pub fn soleSide(kind: Kind) ?Side {
    return switch (kind) {
        .inserted => .after,
        .removed => .before,
        else => null,
    };
}

/// Accepts a box of whole, non-negative pixel coordinates with a positive
/// area that lies within an image of the given size and within max_extent,
/// so each converts exactly to usize. NaN fails every test.
fn fits(box: Box, size: Size) bool {
    const edges: @Vector(4, f64) = .{ box.x, box.y, box.width, box.height };
    const zero: @Vector(4, f64) = @splat(0);
    const width: f64 = @floatFromInt(@min(size.width, max_extent));
    const height: f64 = @floatFromInt(@min(size.height, max_extent));
    return @reduce(.And, edges >= zero) and @reduce(.And, @floor(edges) == edges) and
        box.width > 0 and box.height > 0 and box.right() <= width and box.bottom() <= height;
}

/// Whether the half-open interval from first spanning extent lies within
/// zero to limit, checked without overflow.
fn fitsIn(first: usize, extent: usize, limit: usize) bool {
    return first <= limit and extent <= limit - first;
}

test "a move's displacement is signed and its shift absolute" {
    const down: Move = .{ .before = .{ .y = 10, .height = 4 }, .after = .{ .y = 16, .height = 4 }, .columns = .{ .x = 0, .width = 8 } };
    const up: Move = .{ .before = down.after, .after = down.before, .columns = down.columns };
    try std.testing.expectEqual(@as(isize, 6), down.displacement());
    try std.testing.expectEqual(@as(isize, -6), up.displacement());
    try std.testing.expectEqual(@as(usize, 6), up.shift());
}

test "region selects its side, derives its kind, and edge-touching boxes do not overlap" {
    const here = Box.fromPixels(1, 2, 3, 4);
    const next = Box.fromPixels(4, 2, 2, 4);
    const region: Region = .{ .after = here };
    try std.testing.expectEqual(@as(?Box, null), region.boxOn(.before));
    try std.testing.expectEqual(@as(?Box, here), region.boxOn(.after));
    try std.testing.expectEqual(Kind.inserted, region.kind());
    try std.testing.expectEqual(Kind.removed, (Region{ .before = here }).kind());
    try std.testing.expectEqual(Kind.changed, (Region{ .before = here, .after = next }).kind());
    try std.testing.expectEqual(@as(f64, 0), here.overlap(next));
}

test "a one-sided region's kind gives back the side that holds its box" {
    const here = Box.fromPixels(1, 2, 3, 4);
    for (std.enums.values(Side)) |side| {
        var region: Region = .{};
        switch (side) {
            .before => region.before = here,
            .after => region.after = here,
        }
        try std.testing.expectEqual(@as(?Side, side), soleSide(region.kind()));
    }
    try std.testing.expectEqual(@as(?Side, null), soleSide((Region{ .before = here, .after = here }).kind()));
}

test "caller regions need whole boxes inside their image and a number" {
    const sizes: Sizes = .init(.{ .before = .{ .width = 10, .height = 8 }, .after = .{ .width = 6, .height = 8 } });
    const inside = Box.fromPixels(2, 1, 4, 7);
    try (Region{ .number = 1, .before = inside, .after = inside }).check(sizes);
    var fractional = inside;
    fractional.x += 0.5;
    const invalid = [_]Region{
        .{ .number = 1 },
        .{ .number = 1, .before = fractional },
        .{ .number = 1, .before = Box.fromPixels(2, 1, 0, 7) },
        .{ .number = 1, .after = Box.fromPixels(4, 1, 4, 7) },
        .{ .number = 1, .after = .{ .x = std.math.nan(f64), .y = 0, .width = 1, .height = 1 } },
        .{ .number = 1, .after = .{ .x = -1, .y = 0, .width = 2, .height = 1 } },
    };
    const huge: Sizes = .initFill(.{ .width = std.math.maxInt(usize), .height = 1 });
    const past_extent = Box.fromPixels(max_extent, 0, 1, 1);
    try std.testing.expectError(error.InvalidRegionBox, (Region{ .number = 1, .after = past_extent }).check(huge));
    for (invalid) |region| try std.testing.expectError(error.InvalidRegionBox, region.check(sizes));
    try std.testing.expectError(error.InvalidRegionNumber, (Region{ .before = inside }).check(sizes));
}

test "caller moves need equal displaced rows within both images" {
    const sizes: Sizes = .init(.{ .before = .{ .width = 10, .height = 20 }, .after = .{ .width = 6, .height = 30 } });
    const valid: Move = .{ .before = .{ .y = 2, .height = 10 }, .after = .{ .y = 20, .height = 10 }, .columns = .{ .x = 1, .width = 5 } };
    try valid.check(sizes);
    var invalid: [6]Move = @splat(valid);
    invalid[0].after.y = valid.before.y;
    invalid[1].after.height = 9;
    invalid[2].columns.width = 0;
    invalid[3].columns.width = 6;
    invalid[4].before.y = 11;
    invalid[5].before.height = 0;
    invalid[5].after.height = 0;
    for (invalid) |move| try std.testing.expectError(error.InvalidMove, move.check(sizes));
}

test "caller revealed content needs a non-empty box inside the after image" {
    const sizes: Sizes = .init(.{ .before = .{ .width = 100, .height = 100 }, .after = .{ .width = 10, .height = 20 } });
    const valid: Revealed = .{ .after = .{ .x = 2, .y = 5, .width = 8, .height = 15 } };
    try valid.check(sizes);
    var invalid: [4]Revealed = @splat(valid);
    invalid[0].after.width = 0;
    invalid[1].after.height = 0;
    invalid[2].after.x = 3;
    invalid[3].after.y = 6;
    for (invalid) |revealed| try std.testing.expectError(error.InvalidRevealed, revealed.check(sizes));
}

test {
    std.testing.refAllDecls(@This());
}
