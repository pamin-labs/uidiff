//! Sizes, sides, rectangles, and column and row ranges in device and sheet
//! pixels, and the bounds on an image's dimensions.
const std = @import("std");

/// The coordinate space of a pixel type. Each generic below binds its space
/// in a declaration: an unused parameter is not captured, so both spaces
/// would otherwise be one type.
const PixelSpace = enum { device, sheet };

/// Dimensions in whole pixels: a source image's in device pixels, a rendered
/// sheet's in sheet pixels.
pub const Size = struct {
    /// Number of columns, in device or sheet pixels.
    width: usize,
    /// Number of rows, in device or sheet pixels.
    height: usize,

    /// Returns the pixel count if both axes and their product are supported.
    pub fn pixelCount(self: Size) ?usize {
        if (self.width == 0 or self.height == 0 or self.width > max_extent or self.height > max_extent) return null;
        if (self.height > @divFloor(max_pixels, self.width)) return null;
        return self.width * self.height;
    }
};

/// A whole-pixel rectangle in source device coordinates.
pub const PixelRect = PixelRectFor(.device);
/// A whole-pixel rectangle in rendered sheet coordinates.
pub const SheetRect = PixelRectFor(.sheet);

/// A rectangle in source device pixels.
pub const Box = struct {
    /// Left edge.
    x: f64,
    /// Top edge.
    y: f64,
    /// Width.
    width: f64,
    /// Height.
    height: f64,

    const Self = @This();

    /// Builds a rectangle from integer pixel coordinates.
    pub fn fromPixels(x: usize, y: usize, width: usize, height: usize) Self {
        return .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .width = @floatFromInt(width), .height = @floatFromInt(height) };
    }

    /// Builds a rectangle from a whole-pixel one, the inverse of `wholePixels`.
    pub fn fromRect(rect: PixelRect) Self {
        return fromPixels(rect.x, rect.y, rect.width, rect.height);
    }

    /// Returns the exclusive right edge.
    pub fn right(self: Self) f64 {
        return self.x + self.width;
    }

    /// Returns the exclusive bottom edge.
    pub fn bottom(self: Self) f64 {
        return self.y + self.height;
    }

    /// Reports whether `other` lies inside this box, edges included.
    pub fn contains(self: Self, other: Self) bool {
        return other.x >= self.x and other.y >= self.y and other.right() <= self.right() and other.bottom() <= self.bottom();
    }

    /// Returns the intersection area in square pixels.
    pub fn overlap(self: Self, other: Self) f64 {
        return @max(0, overlapAlong(.column, self, other)) * @max(0, overlapAlong(.row, self, other));
    }

    /// Returns the smallest box enclosing both, or whichever is present.
    pub fn unite(a: ?Self, b: ?Self) ?Self {
        return uniteRects(Self, a, b);
    }

    /// Returns the squared gap between two rectangles of non-negative size,
    /// zero where they touch or overlap. A NaN edge gives an unspecified
    /// result.
    pub fn distanceSquared(self: Self, other: Self) f64 {
        const dx = @max(0, -overlapAlong(.column, self, other));
        const dy = @max(0, -overlapAlong(.row, self, other));
        return dx * dx + dy * dy;
    }

    /// Converts a box with non-negative edges within max_extent to whole
    /// pixels, truncating each edge; the conversion is exact for a box with
    /// whole coordinates.
    pub fn wholePixels(self: Self) PixelRect {
        const x: usize = @intFromFloat(self.x);
        const y: usize = @intFromFloat(self.y);
        const right_edge: usize = @intFromFloat(self.right());
        const bottom_edge: usize = @intFromFloat(self.bottom());
        return .{ .x = x, .y = y, .width = right_edge - x, .height = bottom_edge - y };
    }
};

/// Accumulates the rectangle enclosing whole-pixel runs, one row at a time.
pub const PixelBounds = struct {
    /// Smallest column of any run.
    x: usize,
    /// Smallest row of any run.
    y: usize,
    /// Largest exclusive column end of any run.
    right: usize,
    /// One past the largest row of any run.
    bottom: usize,

    /// Bounds that enclose nothing yet.
    pub const empty: PixelBounds = .{ .x = std.math.maxInt(usize), .y = std.math.maxInt(usize), .right = 0, .bottom = 0 };

    /// Adds the columns [x, right) of row y. Asserts the run is not empty.
    pub fn includeRun(self: *PixelBounds, x: usize, right: usize, y: usize) void {
        std.debug.assert(x < right);
        self.x = @min(self.x, x);
        self.right = @max(self.right, right);
        self.y = @min(self.y, y);
        self.bottom = @max(self.bottom, y + 1);
    }

    /// Returns the rectangle enclosing every run, or null before the first.
    pub fn rect(self: PixelBounds) ?PixelRect {
        // A run is never empty, so right is positive once one is included.
        if (self.right == 0) return null;
        return .{ .x = self.x, .y = self.y, .width = self.right - self.x, .height = self.bottom - self.y };
    }
};

/// Selects the source image for a region or annotation. Exhaustive: a
/// comparison has exactly two images.
pub const Side = enum {
    before,
    after,

    /// Returns the opposite side.
    pub fn other(self: Side) Side {
        return switch (self) {
            .before => .after,
            .after => .before,
        };
    }
};

/// The left or right flank of an outline or a pane; `Side` names before
/// and after.
pub const Flank = enum { left, right };

/// Which end of an extent along an axis: its first index or its last.
pub const ExtentEnd = enum { first, last };

/// The index a search or probe moves along: a column (x) or a row (y).
pub const Axis = enum {
    row,
    column,

    /// Returns the other axis.
    pub fn other(self: Axis) Axis {
        return switch (self) {
            .row => .column,
            .column => .row,
        };
    }

    /// Returns a rectangle's first coordinate and exclusive end along this
    /// axis. `rect` is a `Box` or a whole-pixel rectangle: any value with
    /// fields `x` and `y` and methods `right` and `bottom` in one numeric type.
    pub fn extent(axis: Axis, rect: anytype) [2]@TypeOf(rect.x) {
        const Rect = @TypeOf(rect);
        comptime {
            if (!@hasField(Rect, "x") or !@hasField(Rect, "y") or !@hasDecl(Rect, "right") or !@hasDecl(Rect, "bottom"))
                @compileError("Axis.extent needs fields x and y and methods right and bottom, not " ++ @typeName(Rect));
        }
        return switch (axis) {
            .column => .{ rect.x, rect.right() },
            .row => .{ rect.y, rect.bottom() },
        };
    }
};

/// Source dimensions per side.
pub const Sizes = std.EnumArray(Side, Size);

/// One column range in device pixels: the half-open columns from x to
/// x + width.
pub const ColumnRange = PixelColumns(.device);
/// One column range in sheet pixels.
pub const SheetColumnRange = PixelColumns(.sheet);

/// One aligned row range in device pixels.
pub const RowRange = PixelRows(.device);
/// One preview row range in sheet pixels.
pub const SheetRowRange = PixelRows(.sheet);

/// Bounds a 4K-wide capture to 32,768 rows and keeps individual RGBA8 buffers at most 512 MiB.
pub const max_pixels = 128 * 1024 * 1024;

/// Allows very tall pages while bounding scratch storage that scales with one axis.
pub const max_extent = 2 * @divExact(max_pixels, 4096);

/// Returns the signed displacement from a before row to an after row, positive
/// downward. Asserts both rows fit isize, as rows within max_extent do.
pub fn displacement(before: usize, after: usize) isize {
    return @as(isize, @intCast(after)) - @as(isize, @intCast(before));
}

/// Returns the absolute distance between two rows or two columns, or between
/// two counts.
pub fn shift(before: usize, after: usize) usize {
    return @max(before, after) - @min(before, after);
}

/// Returns the combined canvas: the larger width and the larger height.
pub fn canvasSize(sizes: Sizes) Size {
    const before = sizes.get(.before);
    const after = sizes.get(.after);
    return .{ .width = @max(before.width, after.width), .height = @max(before.height, after.height) };
}

/// Returns the size both sides cover: the smaller width and the smaller height.
pub fn commonSize(sizes: Sizes) Size {
    const before = sizes.get(.before);
    const after = sizes.get(.after);
    return .{ .width = @min(before.width, after.width), .height = @min(before.height, after.height) };
}

/// Reports whether two half-open extents share an index; each is a first
/// index and an exclusive end, as Axis.extent returns them.
pub fn extentsOverlap(a: [2]usize, b: [2]usize) bool {
    return extentsIntersect(a, b) != null;
}

/// Returns the indices two half-open extents share, as a first index and an
/// exclusive end, or null when they share none.
pub fn extentsIntersect(a: [2]usize, b: [2]usize) ?[2]usize {
    const first, const end = sharedBounds(a, b);
    return if (first < end) .{ first, end } else null;
}

/// Returns how far two boxes overlap along `axis`. A negative result is the
/// gap between them. A NaN edge gives an unspecified result.
pub fn overlapAlong(axis: Axis, a: Box, b: Box) f64 {
    const a_first, const a_end = axis.extent(a);
    const b_first, const b_end = axis.extent(b);
    // Comparisons, not @min and @max, which also order NaN: measured smaller;
    // see PR #131.
    return (if (a_end < b_end) a_end else b_end) - (if (a_first > b_first) a_first else b_first);
}

/// Expands a whole-pixel rectangle by `horizontal` columns on the left and
/// right and `vertical` rows above and below, clipping at the origin.
pub fn outsetAxes(rect: anytype, horizontal: usize, vertical: usize) @TypeOf(rect) {
    const x = rect.x -| horizontal;
    const y = rect.y -| vertical;
    return .{ .x = x, .y = y, .width = rect.right() + horizontal - x, .height = rect.bottom() + vertical - y };
}

fn PixelColumns(comptime space: PixelSpace) type {
    return struct {
        const pixel_space = space;

        /// First column in the range.
        x: usize,
        /// Number of columns in the half-open range.
        width: usize,

        /// Returns the exclusive end column.
        pub fn end(self: @This()) usize {
            return self.x + self.width;
        }

        /// Reports whether column x lies in the half-open range, from its
        /// first column up to, not including, end().
        pub fn containsColumn(self: @This(), x: usize) bool {
            return x >= self.x and x - self.x < self.width;
        }
    };
}

fn PixelRows(comptime space: PixelSpace) type {
    return struct {
        const pixel_space = space;

        /// First row in the range.
        y: usize,
        /// Number of rows in the half-open range.
        height: usize,

        /// Returns the exclusive end row.
        pub fn end(self: @This()) usize {
            return self.y + self.height;
        }

        /// Reports whether row y lies in the half-open range, from its first
        /// row up to, not including, end().
        pub fn containsRow(self: @This(), y: usize) bool {
            return y >= self.y and y - self.y < self.height;
        }
    };
}

/// Defines rectangle operations for one coordinate space.
fn PixelRectFor(comptime space: PixelSpace) type {
    return struct {
        const pixel_space = space;

        x: usize,
        y: usize,
        width: usize,
        height: usize,

        const Self = @This();

        /// Expands the rectangle on every side, clipping at the origin.
        pub fn outset(self: Self, n: usize) Self {
            return outsetAxes(self, n, n);
        }

        /// Shrinks the rectangle by a uniform margin.
        pub fn inset(self: Self, n: usize) Self {
            return .{ .x = self.x + n, .y = self.y + n, .width = self.width -| (2 * n), .height = self.height -| (2 * n) };
        }

        /// Reports whether the rectangle covers the specified row.
        pub fn containsRow(self: Self, y: usize) bool {
            return (PixelRows(space){ .y = self.y, .height = self.height }).containsRow(y);
        }

        /// Returns the exclusive right edge.
        pub fn right(self: Self) usize {
            return self.x + self.width;
        }

        /// Returns the exclusive bottom edge.
        pub fn bottom(self: Self) usize {
            return self.y + self.height;
        }

        /// Reports a positive-area overlap in the same pixel space.
        pub fn overlaps(self: Self, other: Self) bool {
            return extentsOverlap(Axis.column.extent(self), Axis.column.extent(other)) and extentsOverlap(Axis.row.extent(self), Axis.row.extent(other));
        }

        /// Returns the part both rectangles cover, or null when they share no
        /// pixel.
        pub fn intersect(self: Self, other: Self) ?Self {
            const x, const right_edge = extentsIntersect(Axis.column.extent(self), Axis.column.extent(other)) orelse return null;
            const y, const bottom_edge = extentsIntersect(Axis.row.extent(self), Axis.row.extent(other)) orelse return null;
            return .{ .x = x, .y = y, .width = right_edge - x, .height = bottom_edge - y };
        }

        /// Returns the smallest rectangle enclosing both, or whichever is present.
        pub fn unite(a: ?Self, b: ?Self) ?Self {
            return uniteRects(Self, a, b);
        }

        /// Returns the squared gap in pixels between rectangles.
        pub fn distanceSquared(self: Self, other: Self) usize {
            const dx = extentsGap(Axis.column.extent(self), Axis.column.extent(other));
            const dy = extentsGap(Axis.row.extent(self), Axis.row.extent(other));
            return dx *| dx +| dy *| dy;
        }
    };
}

/// Returns how many indices lie between two half-open extents: 0 when they
/// share or border an index. Each extent's first index is at most its end.
fn extentsGap(a: [2]usize, b: [2]usize) usize {
    const first, const end = sharedBounds(a, b);
    return first -| end;
}

/// Returns the later first index and the earlier end of two half-open
/// extents, which bound the indices they share.
fn sharedBounds(a: [2]usize, b: [2]usize) [2]usize {
    return .{ @max(a[0], b[0]), @min(a[1], b[1]) };
}

/// The one union of two optional rectangles, over any type with x, y, width,
/// height, right and bottom in one numeric type.
fn uniteRects(comptime Rect: type, optional_a: ?Rect, optional_b: ?Rect) ?Rect {
    const a = optional_a orelse return optional_b;
    const b = optional_b orelse return optional_a;
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .width = @max(a.right(), b.right()) - x, .height = @max(a.bottom(), b.bottom()) - y };
}

test "pixel count accepts a 4K tall page and rejects overflow or empty axes" {
    try std.testing.expectEqual(@as(?usize, max_pixels), (Size{ .width = 4096, .height = @divFloor(max_pixels, 4096) }).pixelCount());
    try std.testing.expectEqual(@as(?usize, null), (Size{ .width = max_extent, .height = max_extent }).pixelCount());
    try std.testing.expectEqual(@as(?usize, null), (Size{ .width = 0, .height = 1 }).pixelCount());
}

test "pixel bounds enclose every run with exclusive ends" {
    var bounds: PixelBounds = .empty;
    try std.testing.expectEqual(@as(?PixelRect, null), bounds.rect());
    bounds.includeRun(4, 5, 7);
    try std.testing.expectEqual(PixelRect{ .x = 4, .y = 7, .width = 1, .height = 1 }, bounds.rect().?);
    bounds.includeRun(1, 3, 2);
    try std.testing.expectEqual(PixelRect{ .x = 1, .y = 2, .width = 4, .height = 6 }, bounds.rect().?);
}

test "whole pixels truncate each edge" {
    const exact = Box.fromPixels(3, 4, 5, 6);
    try std.testing.expectEqual(PixelRect{ .x = 3, .y = 4, .width = 5, .height = 6 }, exact.wholePixels());
    try std.testing.expectEqual(exact, Box.fromRect(exact.wholePixels()));
    const fractional: Box = .{ .x = 1.5, .y = 0.25, .width = 2, .height = 1.5 };
    try std.testing.expectEqual(PixelRect{ .x = 1, .y = 0, .width = 2, .height = 1 }, fractional.wholePixels());
}

test "a box contains another only when every edge lies inside it" {
    const cover = Box.fromPixels(2, 3, 10, 8);
    try std.testing.expect(cover.contains(cover));
    try std.testing.expect(cover.contains(Box.fromPixels(4, 5, 2, 2)));
    try std.testing.expect(!cover.contains(Box.fromPixels(1, 5, 2, 2)));
    try std.testing.expect(!cover.contains(Box.fromPixels(4, 5, 9, 2)));
}

test "overlap along an axis is negative across a gap" {
    const a = Box.fromPixels(0, 0, 10, 4);
    const b = Box.fromPixels(6, 7, 10, 4);
    try std.testing.expectEqual(@as(f64, 4), overlapAlong(.column, a, b));
    try std.testing.expectEqual(@as(f64, 4), overlapAlong(.column, b, a));
    try std.testing.expectEqual(@as(f64, -3), overlapAlong(.row, a, b));
    try std.testing.expectEqual(@as(f64, -3), overlapAlong(.row, b, a));
    const inner = Box.fromPixels(2, 1, 3, 2);
    try std.testing.expectEqual(@as(f64, 3), overlapAlong(.column, a, inner));
    try std.testing.expectEqual(@as(f64, 2), overlapAlong(.row, a, inner));
}

test "extents overlap only where they share an index" {
    try std.testing.expect(extentsOverlap(.{ 2, 6 }, .{ 5, 9 }));
    try std.testing.expect(extentsOverlap(.{ 5, 9 }, .{ 2, 6 }));
    try std.testing.expect(!extentsOverlap(.{ 2, 5 }, .{ 5, 9 }));
    // An empty extent holds no index, even inside another.
    try std.testing.expect(!extentsOverlap(.{ 4, 4 }, .{ 2, 6 }));
    try std.testing.expect(!extentsOverlap(.{ 2, 6 }, .{ 4, 4 }));
}

test "the squared gap between boxes is zero where they touch or overlap" {
    const a = Box.fromPixels(0, 0, 10, 4);
    try std.testing.expectEqual(@as(f64, 3 * 3 + 2 * 2), a.distanceSquared(Box.fromPixels(13, 6, 5, 5)));
    try std.testing.expectEqual(@as(f64, 3 * 3 + 2 * 2), Box.fromPixels(13, 6, 5, 5).distanceSquared(a));
    try std.testing.expectEqual(@as(f64, 2 * 2), a.distanceSquared(Box.fromPixels(4, 6, 2, 2)));
    try std.testing.expectEqual(@as(f64, 0), a.distanceSquared(Box.fromPixels(10, 4, 1, 1)));
    try std.testing.expectEqual(@as(f64, 0), a.distanceSquared(Box.fromPixels(2, 1, 3, 2)));
}

test "the squared gap between pixel rectangles is the squared axis gaps, and zero where they touch, overlap or nest" {
    const a: PixelRect = .{ .x = 2, .y = 1, .width = 8, .height = 3 };
    try std.testing.expectEqual(@as(usize, 3 * 3 + 2 * 2), a.distanceSquared(.{ .x = 13, .y = 6, .width = 5, .height = 5 }));
    try std.testing.expectEqual(@as(usize, 3 * 3 + 2 * 2), (PixelRect{ .x = 13, .y = 6, .width = 5, .height = 5 }).distanceSquared(a));
    try std.testing.expectEqual(@as(usize, 0), a.distanceSquared(.{ .x = 10, .y = 4, .width = 1, .height = 1 }));
    try std.testing.expectEqual(@as(usize, 0), a.distanceSquared(.{ .x = 4, .y = 2, .width = 0, .height = 0 }));
}

test "displacement is after minus before" {
    try std.testing.expectEqual(@as(isize, 3), displacement(2, 5));
    try std.testing.expectEqual(@as(isize, -4), displacement(9, 5));
    try std.testing.expectEqual(@as(isize, 0), displacement(7, 7));
}

test "shift is the absolute displacement" {
    try std.testing.expectEqual(@as(usize, 3), shift(2, 5));
    try std.testing.expectEqual(@as(usize, 4), shift(9, 5));
    try std.testing.expectEqual(@as(usize, 0), shift(7, 7));
}

test "other names the opposite side" {
    try std.testing.expectEqual(Side.after, Side.before.other());
    try std.testing.expectEqual(Side.before, Side.after.other());
}

test "device and sheet pixels are distinct types" {
    try std.testing.expect(PixelRect != SheetRect);
    try std.testing.expect(RowRange != SheetRowRange);
    try std.testing.expect(ColumnRange != SheetColumnRange);
}

test "unite encloses both rectangles or keeps the one present" {
    const a: PixelRect = .{ .x = 2, .y = 5, .width = 3, .height = 1 };
    const b: PixelRect = .{ .x = 4, .y = 1, .width = 6, .height = 2 };
    try std.testing.expectEqual(PixelRect{ .x = 2, .y = 1, .width = 8, .height = 5 }, PixelRect.unite(a, b).?);
    try std.testing.expectEqual(a, PixelRect.unite(a, null).?);
    try std.testing.expectEqual(@as(?Box, null), Box.unite(null, null));
}

test "row and column ranges contain their first index but not their end" {
    const rows: RowRange = .{ .y = 3, .height = 2 };
    try std.testing.expect(!rows.containsRow(2));
    try std.testing.expect(rows.containsRow(3) and rows.containsRow(4));
    try std.testing.expect(!rows.containsRow(5));
    try std.testing.expect(!(RowRange{ .y = 3, .height = 0 }).containsRow(3));
    const columns: ColumnRange = .{ .x = 0, .width = 1 };
    try std.testing.expect(columns.containsColumn(0));
    try std.testing.expect(!columns.containsColumn(1));
    try std.testing.expect(!(ColumnRange{ .x = 7, .width = 0 }).containsColumn(7));
    const rect: PixelRect = .{ .x = 9, .y = 3, .width = 1, .height = 2 };
    try std.testing.expect(rect.containsRow(4) and !rect.containsRow(5));
}

test "intersect keeps the shared pixels and refuses a touch or an empty side" {
    const a: PixelRect = .{ .x = 2, .y = 1, .width = 6, .height = 4 };
    const b: PixelRect = .{ .x = 5, .y = 3, .width = 9, .height = 1 };
    try std.testing.expectEqual(PixelRect{ .x = 5, .y = 3, .width = 3, .height = 1 }, a.intersect(b).?);
    try std.testing.expectEqual(a, a.intersect(a).?);
    try std.testing.expectEqual(@as(?PixelRect, null), a.intersect(.{ .x = 8, .y = 1, .width = 2, .height = 4 }));
    try std.testing.expectEqual(@as(?PixelRect, null), a.intersect(.{ .x = 4, .y = 2, .width = 0, .height = 2 }));
}

test {
    std.testing.refAllDecls(@This());
}
