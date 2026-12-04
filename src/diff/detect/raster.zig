//! Rasters the mask is written over: strided crops of an image and virtual
//! backdrops, how a pixel of one is sampled, and the neighborhood around it.
const std = @import("std");
const value = @import("../../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;
const Size = value.Size;

/// A strided crop or a virtual backdrop over an image.
pub const Raster = struct {
    image: Image,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    background: Background = .none,

    /// Supplies regular pixels, a row margin, or a repeated row.
    const Background = union(enum) { none, margin, row: []const Pixel };

    /// Returns a virtual backdrop over the same crop that repeats its first
    /// column along each row.
    pub fn marginBackdrop(self: Raster) Raster {
        var backdrop = self;
        backdrop.background = .margin;
        return backdrop;
    }

    /// Returns a virtual backdrop over the same crop that repeats `row`.
    /// Asserts the row covers the crop.
    pub fn rowBackdrop(self: Raster, row: []const Pixel) Raster {
        std.debug.assert(self.x + self.width <= row.len);
        var backdrop = self;
        // The repeated row may come from a narrower image. Limit only the
        // virtual backdrop's extent, keeping its neighbor loads in bounds.
        backdrop.image.width = @min(self.image.width, row.len);
        backdrop.image.pixels = self.image.pixels[0 .. backdrop.image.width * self.image.height];
        backdrop.background = .{ .row = row };
        return backdrop;
    }
};

/// A raster prepared for sampling: its plane, stride and repeat masks.
pub const SampledRaster = struct {
    image: Image,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    pixels: []const Pixel,
    stride: usize,
    x_mask: usize,
    column_origin: usize,
    row_len: usize,
    real: bool,

    /// Selects the plane, stride and repeat masks `raster` is sampled through.
    pub fn init(raster: Raster) SampledRaster {
        const stride, const pixels, const x_mask, const column_origin, const row_len = switch (raster.background) {
            .none => .{ raster.image.width, raster.image.pixels, std.math.maxInt(usize), @as(usize, 0), raster.width },
            .margin => .{ raster.image.width, raster.image.pixels, @as(usize, 0), raster.x, @as(usize, 1) },
            .row => |repeated| .{ @as(usize, 0), repeated, std.math.maxInt(usize), @as(usize, 0), raster.width },
        };
        return .{
            .image = raster.image,
            .x = raster.x,
            .y = raster.y,
            .width = raster.width,
            .height = raster.height,
            .pixels = pixels,
            .stride = stride,
            .x_mask = x_mask,
            .column_origin = column_origin,
            .row_len = row_len,
            .real = raster.background == .none,
        };
    }

    /// Returns row y of the raster, or its one repeated pixel.
    pub fn row(self: SampledRaster, y: usize) []const Pixel {
        // The crop fits the source image or the selected repeated row.

        return self.pixels[self.index(self.x, self.y + y)..][0..self.row_len];
    }

    /// Returns the `len` pixels from (x, y) in image coordinates along a
    /// row, or the one pixel a margin backdrop repeats along them.
    pub fn run(self: SampledRaster, x: usize, y: usize, len: usize) []const Pixel {
        return self.pixels[self.index(x, y)..][0..if (self.x_mask == 0) 1 else len];
    }

    /// Returns the pixel at (x, y) in raster coordinates.
    pub fn at(self: SampledRaster, x: usize, y: usize) Pixel {
        return self.sample(self.x + x, self.y + y);
    }

    /// Returns the pixel at (x, y) in image coordinates.
    pub fn sample(self: SampledRaster, x: usize, y: usize) Pixel {
        // All neighbor lookups are clamped to the source extent.

        return self.pixels[self.index(x, y)];
    }

    /// Returns the index in `pixels` of (x, y) in image coordinates.
    pub fn index(self: SampledRaster, x: usize, y: usize) usize {
        // Validated coordinates keep the affine index within the selected
        // plane. A zero stride or mask repeats its row or column.
        return y * self.stride + (x & self.x_mask) + self.column_origin;
    }
};

/// The pixels within a radius of a pixel that an extent holds, in the
/// coordinates the pixel is given in.
pub const Neighborhood = struct {
    /// Columns of the neighborhood.
    x: Interval,
    /// Rows of the neighborhood.
    y: Interval,

    /// One axis of a neighborhood: `first` up to the exclusive `end`.
    pub const Interval = struct {
        /// The first index in the interval.
        first: usize,
        /// The index just past the interval.
        end: usize,

        /// Returns the indices within `radius` of `center` that lie below
        /// `limit`. Asserts the center is below the limit, so the interval
        /// holds it.
        pub fn around(center: usize, radius: usize, limit: usize) Interval {
            std.debug.assert(center < limit);
            // Adding radius + 1 at once leaves one overflow check for a constant radius.
            return .{ .first = center -| radius, .end = @min(center + (radius + 1), limit) };
        }

        /// Returns the number of indices in the interval.
        pub fn len(self: Interval) usize {
            return self.end - self.first;
        }
    };

    /// Returns the pixels within `radius` of (x, y) that an extent of `size` holds.
    pub fn init(x: usize, y: usize, radius: usize, size: Size) Neighborhood {
        return .{ .x = .around(x, radius, size.width), .y = .around(y, radius, size.height) };
    }
};

test "prepared sampling preserves cropped, repeated-column and repeated-row coordinates" {
    const pixels = [_]Pixel{
        .{ 11, 0, 0, 255 }, .{ 22, 0, 0, 255 }, .{ 33, 0, 0, 255 },
        .{ 44, 0, 0, 255 }, .{ 55, 0, 0, 255 }, .{ 66, 0, 0, 255 },
    };
    const raster: Raster = .{
        .image = .{ .width = 3, .height = 2, .pixels = &pixels },
        .x = 1,
        .y = 0,
        .width = 2,
        .height = 2,
    };
    const cropped = SampledRaster.init(raster);
    try std.testing.expectEqualSlices(Pixel, pixels[4..6], cropped.row(1));
    try std.testing.expectEqual(pixels[5], cropped.at(1, 1));

    const margin = SampledRaster.init(raster.marginBackdrop());
    try std.testing.expectEqualSlices(Pixel, pixels[4..5], margin.row(1));
    try std.testing.expectEqual(pixels[4], margin.at(1, 1));

    const repeated = SampledRaster.init(raster.rowBackdrop(pixels[0..3]));
    try std.testing.expectEqualSlices(Pixel, pixels[1..3], repeated.row(1));
    try std.testing.expectEqual(pixels[2], repeated.at(1, 1));
}

test "a neighborhood clips at the origin and the extent" {
    const size: Size = .{ .width = 10, .height = 4 };
    const Interval = Neighborhood.Interval;
    try std.testing.expectEqual(Neighborhood{ .x = .{ .first = 0, .end = 4 }, .y = .{ .first = 0, .end = 3 } }, Neighborhood.init(1, 0, 2, size));
    try std.testing.expectEqual(Neighborhood{ .x = .{ .first = 7, .end = 10 }, .y = .{ .first = 1, .end = 4 } }, Neighborhood.init(9, 3, 2, size));
    try std.testing.expectEqual(Interval{ .first = 4, .end = 7 }, Interval.around(5, 1, 10));
    try std.testing.expectEqual(@as(usize, 3), Interval.around(5, 1, 10).len());
}

test {
    std.testing.refAllDecls(@This());
}
