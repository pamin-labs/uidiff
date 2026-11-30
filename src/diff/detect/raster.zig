//! Rasters the mask is written over: strided crops of an image and virtual
//! backdrops, and how a pixel of one is sampled.
const std = @import("std");
const value = @import("../../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;

/// A strided crop or a virtual backdrop over an image.
pub const Raster = struct {
    image: Image,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    background: Background = .none,

    /// Supplies regular pixels, a row margin, or a repeated row.
    pub const Background = union(enum) { none, margin, row: []const Pixel };
};

/// A raster prepared for sampling: its plane, stride and repeat masks.
pub const SampledRaster = struct {
    image: Image,
    left: usize,
    top: usize,
    width: usize,
    height: usize,
    pixels: []const Pixel,
    stride: usize,
    x_mask: usize,
    offset: usize,
    row_len: usize,
    real: bool,

    pub fn init(raster: Raster) SampledRaster {
        const stride, const pixels, const x_mask, const offset, const row_len = switch (raster.background) {
            .none => .{ raster.image.width, raster.image.pixels, std.math.maxInt(usize), @as(usize, 0), raster.width },
            .margin => .{ raster.image.width, raster.image.pixels, @as(usize, 0), raster.left, @as(usize, 1) },
            .row => |row_| .{ @as(usize, 0), row_, std.math.maxInt(usize), @as(usize, 0), raster.width },
        };
        return .{
            .image = raster.image,
            .left = raster.left,
            .top = raster.top,
            .width = raster.width,
            .height = raster.height,
            .pixels = pixels,
            .stride = stride,
            .x_mask = x_mask,
            .offset = offset,
            .row_len = row_len,
            .real = raster.background == .none,
        };
    }

    /// Returns row y of the raster, or its one repeated pixel.
    pub inline fn row(self: SampledRaster, y: usize) []const Pixel {
        // The crop fits the source image or the selected repeated row.

        return self.pixels[self.index(self.left, self.top + y)..][0..self.row_len];
    }

    /// Returns the pixel at (x, y) in raster coordinates.
    pub inline fn at(self: SampledRaster, x: usize, y: usize) Pixel {
        return self.sample(self.left + x, self.top + y);
    }

    /// Returns the pixel at (x, y) in image coordinates.
    pub inline fn sample(self: SampledRaster, x: usize, y: usize) Pixel {
        // All neighbour lookups are clamped to the source extent.

        return self.pixels[self.index(x, y)];
    }

    /// Returns the index in `pixels` of (x, y) in image coordinates.
    pub inline fn index(self: SampledRaster, x: usize, y: usize) usize {
        // Validated coordinates keep the affine index within the selected
        // plane. A zero stride or mask repeats its row or column.
        return y * self.stride + (x & self.x_mask) + self.offset;
    }
};

test "prepared sampling preserves cropped, repeated-column and repeated-row coordinates" {
    const pixels = [_]Pixel{
        .{ 11, 0, 0, 255 }, .{ 22, 0, 0, 255 }, .{ 33, 0, 0, 255 },
        .{ 44, 0, 0, 255 }, .{ 55, 0, 0, 255 }, .{ 66, 0, 0, 255 },
    };
    var raster: Raster = .{
        .image = .{ .width = 3, .height = 2, .pixels = &pixels },
        .left = 1,
        .top = 0,
        .width = 2,
        .height = 2,
    };
    const cropped = SampledRaster.init(raster);
    try std.testing.expectEqualSlices(Pixel, pixels[4..6], cropped.row(1));
    try std.testing.expectEqual(pixels[5], cropped.at(1, 1));

    raster.background = .margin;
    const margin = SampledRaster.init(raster);
    try std.testing.expectEqualSlices(Pixel, pixels[4..5], margin.row(1));
    try std.testing.expectEqual(pixels[4], margin.at(1, 1));

    raster.background = .{ .row = pixels[0..3] };
    const repeated = SampledRaster.init(raster);
    try std.testing.expectEqualSlices(Pixel, pixels[1..3], repeated.row(1));
    try std.testing.expectEqual(pixels[2], repeated.at(1, 1));
}

test {
    std.testing.refAllDecls(@This());
}
