//! Borrowed RGBA8 pixels and their byte bounds, shared across layers.
const std = @import("std");
const geometry = @import("geometry.zig");
const Size = geometry.Size;
const max_pixels = geometry.max_pixels;

/// Red, green, blue and alpha channels in byte order.
pub const Pixel = [4]u8;

/// A borrowed, tightly packed, row-major RGBA8 image in device pixels.
pub const Image = struct {
    /// Number of pixels in each row.
    width: usize,
    /// Number of rows in the image.
    height: usize,
    /// Borrowed row-major data with exactly width * height pixels for a valid image.
    pixels: []const Pixel,

    /// A malformed packed image or encoded stream.
    pub const Invalid = error{InvalidImage};

    /// Returns dimensions without inspecting the pixel buffer.
    pub fn size(self: Image) Size {
        return .{ .width = self.width, .height = self.height };
    }

    /// Checks dimensions and requires exactly one packed pixel per coordinate.
    pub fn valid(self: Image) bool {
        return self.pixels.len == (self.size().pixelCount() orelse return false);
    }

    /// Reports whether every pixel has full alpha coverage.
    pub fn isOpaque(self: Image) bool {
        // One alpha test per block of four vectors instead of one per vector:
        // AND keeps an alpha byte at 255 only if every pixel's alpha is 255.
        const block = 4 * pixel_lanes;
        const Words = @Vector(block, u32);
        const alpha: u32 = @bitCast(Pixel{ 0, 0, 0, 255 });
        var i: usize = 0;
        while (i + block <= self.pixels.len) : (i += block) {
            const rgba: Words = @bitCast(self.pixels[i..][0..block].*);
            if (@reduce(.And, rgba) & alpha != alpha) return false;
        }
        for (self.pixels[i..]) |p| if (!isOpaquePixel(p)) return false;
        return true;
    }

    /// Borrows row y. Requires a valid image and y less than height.
    pub fn row(self: Image, y: usize) []const Pixel {
        return self.pixels[y * self.width ..][0..self.width];
    }

    /// Borrows the columns of row y of a valid image. Asserts y is within
    /// the image and the columns within its width.
    pub fn rowRun(self: Image, y: usize, columns: geometry.ColumnRange) []const Pixel {
        std.debug.assert(y < self.height);
        std.debug.assert(columns.x <= self.width);
        std.debug.assert(columns.width <= self.width - columns.x);
        return self.row(y)[columns.x..][0..columns.width];
    }

    /// Borrows the RGBA bytes of a run wholly within row y of a valid image.
    pub fn rowBytes(self: Image, y: usize, x: usize, width: usize) []const u8 {
        return std.mem.sliceAsBytes(self.rowRun(y, .{ .x = x, .width = width }));
    }
};

/// The borrowed source images in comparison order.
pub const Pair = struct {
    /// Borrowed image from before the change.
    before: Image,
    /// Borrowed image from after the change.
    after: Image,

    /// Returns the borrowed image for the selected side.
    pub fn get(self: Pair, side: geometry.Side) Image {
        return switch (side) {
            .before => self.before,
            .after => self.after,
        };
    }

    /// Returns the dimensions of each side.
    pub fn sizes(self: Pair) geometry.Sizes {
        return .init(.{ .before = self.before.size(), .after = self.after.size() });
    }

    /// Returns the combined canvas: the larger width and height of the two images.
    pub fn canvas(self: Pair) Size {
        return .{ .width = @max(self.before.width, self.after.width), .height = @max(self.before.height, self.after.height) };
    }

    /// Returns the common part: the smaller width and height of the two images.
    pub fn common(self: Pair) Size {
        return .{ .width = @min(self.before.width, self.after.width), .height = @min(self.before.height, self.after.height) };
    }

    /// Returns the side with more rows, after when both have as many.
    pub fn taller(self: Pair) geometry.Side {
        return if (self.before.height > self.after.height) .before else .after;
    }
};

/// Packed RGBA8 lanes are 4 on SSE2 and NEON, and 8 on AVX2. Without SIMD the compiler splits the 4-lane fallback into scalars.
pub const pixel_lanes = std.simd.suggestVectorLength(u32) orelse 4;

/// The largest encoded input accepted in bytes. The allowance over an RGBA8
/// image of max_pixels covers container and row-filter overhead.
pub const max_encoded_bytes = @divFloor(max_pixels * @sizeOf(Pixel), 100) * 101;

/// The most memory one decode may hold, in bytes. The PNG and JPEG binding
/// refuses a header whose budget is larger and charges every allocation
/// against that budget. WebP charges its output and scratch buffers to it.
pub const max_decode_bytes = 3 * 1024 * 1024 * 1024;

/// Returns the same borrowed images with their sides exchanged.
pub fn reversePair(pair: Pair) Pair {
    return .{ .before = pair.after, .after = pair.before };
}

/// Compares all four channels of two pixels at once.
pub fn samePixel(a: Pixel, b: Pixel) bool {
    return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
}

/// Reports whether a pixel has full alpha coverage.
pub fn isOpaquePixel(p: Pixel) bool {
    return p[3] == 255;
}

/// Reports whether both pixels have full alpha coverage.
pub fn bothOpaque(a: Pixel, b: Pixel) bool {
    return isOpaquePixel(a) and isOpaquePixel(b);
}

/// Packs a lane mask into an integer whose bit i is lane i, on either byte order.
pub fn laneBits(comptime count: usize, mask: @Vector(count, bool)) @Int(.unsigned, count) {
    const bits: @Int(.unsigned, count) = @bitCast(mask);
    return if (@import("builtin").target.cpu.arch.endian() == .little) bits else @bitReverse(bits);
}

test "samePixel compares every channel" {
    try std.testing.expect(samePixel(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 4 }));
    try std.testing.expect(!samePixel(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 5 }));
}

test "the pair's common part and taller side" {
    const pixels: [6]Pixel = @splat(.{ 0, 0, 0, 255 });
    const wide: Image = .{ .width = 3, .height = 1, .pixels = pixels[0..3] };
    const tall: Image = .{ .width = 1, .height = 2, .pixels = pixels[0..2] };
    const pair: Pair = .{ .before = wide, .after = tall };
    try std.testing.expectEqual(Size{ .width = 1, .height = 1 }, pair.common());
    try std.testing.expectEqual(geometry.Side.after, pair.taller());
    try std.testing.expectEqual(geometry.Side.before, reversePair(pair).taller());
    try std.testing.expectEqual(geometry.Side.after, (Pair{ .before = wide, .after = wide }).taller());
}

test "bothOpaque needs full alpha on both pixels" {
    try std.testing.expect(bothOpaque(.{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 }));
    try std.testing.expect(!bothOpaque(.{ 1, 2, 3, 254 }, .{ 4, 5, 6, 255 }));
    try std.testing.expect(!bothOpaque(.{ 1, 2, 3, 255 }, .{ 4, 5, 6, 0 }));
}

test "rows use the packed stride" {
    const pixels = [_]Pixel{ .{ 1, 0, 0, 255 }, .{ 2, 0, 0, 255 }, .{ 3, 0, 0, 255 }, .{ 4, 0, 0, 255 } };
    const image: Image = .{ .width = 2, .height = 2, .pixels = &pixels };
    try std.testing.expectEqualSlices(Pixel, pixels[2..], image.row(1));
    try std.testing.expectEqualSlices(Pixel, pixels[3..], image.rowRun(1, .{ .x = 1, .width = 1 }));
    try std.testing.expectEqualSlices(u8, &.{}, image.rowBytes(1, 2, 0));
}

test "opacity finds a translucent pixel in any block and in the tail" {
    var pixels: [8 * pixel_lanes + 3]Pixel = undefined;
    @memset(&pixels, .{ 9, 8, 7, 255 });
    const image: Image = .{ .width = pixels.len, .height = 1, .pixels = &pixels };
    try std.testing.expect(image.isOpaque());
    for (&pixels) |*p| {
        p[3] = 254;
        try std.testing.expect(!image.isOpaque());
        p[3] = 255;
    }
}

test "lane bits follow lane order" {
    const mask: @Vector(5, bool) = .{ true, false, false, true, false };
    try std.testing.expectEqual(@as(u5, 0b01001), laneBits(5, mask));
}

test {
    std.testing.refAllDecls(@This());
}
