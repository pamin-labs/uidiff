//! Sizes, sides and rectangles in device and sheet pixels.
const std = @import("std");
const image = @import("image.zig");
const Size = image.Size;

const PixelSpace = enum { device, sheet };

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

    /// Returns the exclusive right edge.
    pub fn right(self: Self) f64 {
        return self.x + self.width;
    }

    /// Returns the exclusive bottom edge.
    pub fn bottom(self: Self) f64 {
        return self.y + self.height;
    }

    /// Returns the intersection area in square pixels.
    pub fn overlap(self: Self, other: Self) f64 {
        return @max(0, @min(self.right(), other.right()) - @max(self.x, other.x)) *
            @max(0, @min(self.bottom(), other.bottom()) - @max(self.y, other.y));
    }

    /// Returns the squared gap between two rectangles.
    pub fn distanceSquared(self: Self, other: Self) f64 {
        const dx = @max(0, other.x - self.right(), self.x - other.right());
        const dy = @max(0, other.y - self.bottom(), self.y - other.bottom());
        return dx * dx + dy * dy;
    }

    /// Converts a box that passed Region.check to whole pixels.
    pub fn wholePixels(self: Self) PixelRect {
        // Region.check accepts only whole, non-negative coordinates within
        // max_extent, so each conversion is exact and in range.
        return .{ .x = @intFromFloat(self.x), .y = @intFromFloat(self.y), .width = @intFromFloat(self.width), .height = @intFromFloat(self.height) };
    }
};

/// Selects the source image for a region or annotation. Exhaustive: a
/// comparison has exactly two images.
pub const Side = enum { before, after };

/// Source dimensions per side, which caller-built regions and moves are checked against.
pub const Sizes = std.EnumArray(Side, Size);

/// One aligned row range in device pixels.
pub const RowRange = PixelRows(.device);
/// One preview row range in sheet pixels.
pub const SheetRowRange = PixelRows(.sheet);

fn PixelRows(comptime _: PixelSpace) type {
    return struct {
        /// First row in the range.
        y: usize,
        /// Number of rows in the half-open range.
        height: usize,
    };
}

/// Defines rectangle operations for one coordinate space.
fn PixelRectFor(comptime _: PixelSpace) type {
    return struct {
        x: usize,
        y: usize,
        width: usize,
        height: usize,

        const Self = @This();

        /// Expands the rectangle on every side, clipping at the origin.
        pub fn outset(self: Self, n: usize) Self {
            const x = self.x -| n;
            const y = self.y -| n;
            return .{ .x = x, .y = y, .width = self.x + self.width + n - x, .height = self.y + self.height + n - y };
        }

        /// Shrinks the rectangle by a uniform margin.
        pub fn inset(self: Self, n: usize) Self {
            return .{ .x = self.x + n, .y = self.y + n, .width = self.width -| (2 * n), .height = self.height -| (2 * n) };
        }

        /// Reports whether the rectangle covers the specified row.
        pub fn containsRow(self: Self, y: usize) bool {
            return y >= self.y and y - self.y < self.height;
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
            return self.x < other.right() and other.x < self.right() and self.y < other.bottom() and other.y < self.bottom();
        }

        /// Returns the squared gap in pixels between rectangles.
        pub fn distanceSquared(self: Self, other: Self) usize {
            const dx = @max(self.x -| other.right(), other.x -| self.right());
            const dy = @max(self.y -| other.bottom(), other.y -| self.bottom());
            return dx *| dx +| dy *| dy;
        }
    };
}

test {
    std.testing.refAllDecls(@This());
}
