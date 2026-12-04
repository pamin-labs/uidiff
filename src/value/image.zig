//! Borrowed RGBA8 pixels, their byte bounds and the packed pixel kernels:
//! equality and the first or last difference of a run, a 64-byte block and
//! one vector step, shared across layers.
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
        // One alpha test per four vector steps instead of one per step: AND
        // keeps an alpha byte at 255 only if every pixel's alpha is 255.
        const alpha_step = 4 * pixel_lanes;
        var i: usize = 0;
        while (i + alpha_step <= self.pixels.len) : (i += alpha_step) {
            const folded: @Vector(1, u32) = @splat(@reduce(.And, loadWords(alpha_step, self.pixels[i..][0..alpha_step])));
            if (!opaqueWords(1, folded)[0]) return false;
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

/// The pixel of a run a difference scan starts from.
const From = enum { first, last };

/// Packed RGBA8 lanes are 4 on SSE2 and NEON, and 8 on AVX2. Without SIMD the compiler splits the 4-lane fallback into scalars.
pub const pixel_lanes = std.simd.suggestVectorLength(u32) orelse 4;

/// Sixteen packed RGBA pixels are 64 bytes.
const block_pixels = 16;

/// The largest encoded input accepted in bytes. The allowance over an RGBA8
/// image of max_pixels covers container and row-filter overhead.
pub const max_encoded_bytes = @divFloor(max_pixels * @sizeOf(Pixel), 100) * 101;

/// The most memory one decode may hold, in bytes; the codec clamps a
/// caller's budget to it.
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

/// Compares packed RGBA runs without reading past either slice. Out of line
/// because inlining measured larger on every target but aarch64 macOS with
/// Zig 0.17.1; see PR #105.
pub noinline fn sameRun(a: []const Pixel, b: []const Pixel) bool {
    return a.len == b.len and findDiff(.first, a, b) == null;
}

/// Reports whether every pixel of a run repeats its first, comparing the run
/// with itself shifted by one pixel. Asserts the run is not empty.
pub fn uniformRun(run: []const Pixel) bool {
    std.debug.assert(run.len > 0);
    return sameRun(run[1..], run[0 .. run.len - 1]);
}

/// Finds the index nearest the first or last pixel where two runs differ.
/// Scans whole blocks, then vector steps, then single pixels, all from that
/// pixel. Asserts both runs have equal length.
pub fn findDiff(comptime from: From, a: []const Pixel, b: []const Pixel) ?usize {
    std.debug.assert(a.len == b.len);
    var remaining = a.len;
    while (remaining >= block_pixels) : (remaining -= block_pixels) {
        const x = next(from, a.len, remaining, block_pixels);
        if (!sameWords(block_pixels, loadWords(block_pixels, a[x..][0..block_pixels]), b[x..][0..block_pixels])) break;
    }
    while (remaining >= pixel_lanes) : (remaining -= pixel_lanes) {
        const x = next(from, a.len, remaining, pixel_lanes);
        if (!sameLanes(loadLanes(a[x..][0..pixel_lanes]), b[x..][0..pixel_lanes])) break;
    }
    while (remaining > 0) : (remaining -= 1) {
        const x = next(from, a.len, remaining, 1);
        if (!samePixel(a[x], b[x])) return x;
    }
    return null;
}

/// Compares one vector step of packed pixels, already loaded as words, with
/// another step's pixels.
pub fn sameLanes(loaded: @Vector(pixel_lanes, u32), pixels: *const [pixel_lanes]Pixel) bool {
    return sameWords(pixel_lanes, loaded, pixels);
}

/// Reports, per lane, whether one vector step of packed pixels, already
/// loaded as words, has full alpha coverage.
pub fn opaqueLanes(loaded: @Vector(pixel_lanes, u32)) @Vector(pixel_lanes, bool) {
    return opaqueWords(pixel_lanes, loaded);
}

/// Loads one vector step of packed pixels as 32-bit words.
pub fn loadLanes(pixels: *const [pixel_lanes]Pixel) @Vector(pixel_lanes, u32) {
    return loadWords(pixel_lanes, pixels);
}

// Compares count packed pixels, already loaded as words, with count pixels
// in a single reduction.
fn sameWords(comptime count: usize, loaded: @Vector(count, u32), pixels: *const [count]Pixel) bool {
    return @reduce(.And, loaded == loadWords(count, pixels));
}

// Tests the alpha byte of count packed words in place, so no byte-order
// switch is needed.
fn opaqueWords(comptime count: usize, words: @Vector(count, u32)) @Vector(count, bool) {
    const alpha: @Vector(count, u32) = @splat(@bitCast(Pixel{ 0, 0, 0, 255 }));
    return words & alpha == alpha;
}

// Loads count packed pixels as 32-bit words, one word per pixel.
fn loadWords(comptime count: usize, pixels: *const [count]Pixel) @Vector(count, u32) {
    return @bitCast(pixels.*);
}

// The start of the next `count` pixels a scan from `from` reads, with
// `remaining` pixels of a run of length `len` not yet read.
fn next(comptime from: From, len: usize, remaining: usize, count: usize) usize {
    std.debug.assert(remaining <= len);
    std.debug.assert(count <= remaining);
    return if (from == .first) len - remaining else remaining - count;
}

test "opaqueLanes tests only each lane's alpha" {
    var pixels: [pixel_lanes]Pixel = @splat(.{ 0, 0, 0, 255 });
    pixels[0] = .{ 255, 255, 255, 254 };
    const all_but_first = ~@as(@Int(.unsigned, pixel_lanes), 1);
    try std.testing.expectEqual(all_but_first, laneBits(pixel_lanes, opaqueLanes(loadLanes(&pixels))));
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

test "opacity finds a translucent pixel in any alpha step and in the tail" {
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

test "sameLanes compares every lane" {
    const step: [pixel_lanes]Pixel = @splat(.{ 9, 9, 9, 9 });
    try std.testing.expect(sameLanes(loadLanes(&step), &step));
    var other = step;
    other[pixel_lanes - 1][0] = 8;
    try std.testing.expect(!sameLanes(loadLanes(&step), &other));
}

test "findDiff finds the difference nearest each end in every tier" {
    const original: [2 * block_pixels + pixel_lanes + 3]Pixel = @splat(.{ 13, 27, 92, 255 });
    try std.testing.expectEqual(null, findDiff(.first, &original, &original));
    try std.testing.expectEqual(null, findDiff(.last, &original, &original));
    for (0..original.len) |index| {
        var changed = original;
        changed[index][3] = 128;
        try std.testing.expectEqual(index, findDiff(.first, &original, &changed));
        try std.testing.expectEqual(index, findDiff(.last, &original, &changed));
    }
    var both = original;
    both[1][0] = 0;
    both[original.len - 2][0] = 0;
    try std.testing.expectEqual(1, findDiff(.first, &original, &both));
    try std.testing.expectEqual(original.len - 2, findDiff(.last, &original, &both));
}

test "block and tail comparisons find differences in every lane" {
    const original: [2 * block_pixels + 3]Pixel = @splat(.{ 13, 27, 92, 255 });
    var changed = original;
    try std.testing.expect(sameRun(&original, &changed));
    try std.testing.expect(!sameRun(&original, changed[1..]));
    for (&changed) |*pixel| {
        pixel[3] = 128;
        try std.testing.expect(!sameRun(&original, &changed));
        pixel[3] = 255;
    }
}

test "a run is uniform only when every pixel repeats its first" {
    var run: [2 * block_pixels + 3]Pixel = @splat(.{ 4, 5, 6, 255 });
    try std.testing.expect(uniformRun(run[0..1]));
    try std.testing.expect(uniformRun(&run));
    for (&run) |*pixel| {
        pixel[0] = 7;
        try std.testing.expect(!uniformRun(&run));
        pixel[0] = 4;
    }
}

test {
    std.testing.refAllDecls(@This());
}
