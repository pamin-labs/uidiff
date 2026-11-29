//! Pixel equality kernels: a run, a 64-byte block and one vector step.
const std = @import("std");
const value = @import("../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;

/// A run of columns in device pixels.
pub const Span = struct {
    left: usize,
    width: usize,

    /// Borrows the span of row y. Requires a valid image, y less than its
    /// height and the span within its width.
    pub fn of(self: Span, image: Image, y: usize) []const Pixel {
        return image.rowSegment(y, self.left, self.width);
    }
};

/// Sixteen packed RGBA pixels are 64 bytes.
pub const block_pixels = 16;

/// Compares packed RGBA runs without reading past either slice.
pub noinline fn sameRun(a: []const Pixel, b: []const Pixel) bool {
    if (a.len != b.len) return false;
    const end = a.len - a.len % block_pixels;
    var x: usize = 0;
    while (x < end) : (x += block_pixels) if (!sameBlock(a[x..][0..block_pixels], b[x..][0..block_pixels])) return false;
    return std.mem.eql(u8, std.mem.sliceAsBytes(a[end..]), std.mem.sliceAsBytes(b[end..]));
}

/// Reports whether rows [y, y + count) of a valid image all show `expected`
/// across the span.
pub fn sameRows(image: Image, y: usize, count: usize, span: Span, expected: []const Pixel) bool {
    for (y..y + count) |row| if (!sameRun(span.of(image, row), expected)) return false;
    return true;
}

/// Reports whether rows [y, y + count) of a valid image all repeat row y
/// across the span. Requires count of at least one.
pub fn uniformRows(image: Image, y: usize, count: usize, span: Span) bool {
    return sameRows(image, y + 1, count - 1, span, span.of(image, y));
}

/// Compares one block of packed pixels with a single reduction.
pub inline fn sameBlock(a: *const [block_pixels]Pixel, b: *const [block_pixels]Pixel) bool {
    const va: @Vector(block_pixels, u32) = @bitCast(a.*);
    const vb: @Vector(block_pixels, u32) = @bitCast(b.*);
    return @reduce(.And, va == vb);
}

/// Compares one vector step of packed pixels, already loaded as words, with
/// a block's pixels.
pub fn sameLanes(loaded: @Vector(value.pixel_lanes, u32), block: *const [value.pixel_lanes]Pixel) bool {
    return @reduce(.And, loaded == load(block));
}

/// Loads one vector step of packed pixels as 32-bit words.
pub fn load(block: *const [value.pixel_lanes]Pixel) @Vector(value.pixel_lanes, u32) {
    return @bitCast(block.*);
}

test "sameLanes compares every lane" {
    const block: [value.pixel_lanes]Pixel = @splat(.{ 9, 9, 9, 9 });
    try std.testing.expect(sameLanes(load(&block), &block));
    var other = block;
    other[value.pixel_lanes - 1][0] = 8;
    try std.testing.expect(!sameLanes(load(&block), &other));
}

test "row views compare only their span and rows" {
    var pixels: [4 * 3]Pixel = @splat(.{ 1, 2, 3, 255 });
    pixels[2 * 4 + 3] = .{ 9, 9, 9, 255 };
    const image: Image = .{ .width = 4, .height = 3, .pixels = &pixels };
    const left: Span = .{ .left = 0, .width = 3 };
    const right: Span = .{ .left = 1, .width = 3 };
    try std.testing.expect(uniformRows(image, 0, 3, left));
    try std.testing.expect(uniformRows(image, 0, 2, right));
    try std.testing.expect(!uniformRows(image, 0, 3, right));
    try std.testing.expect(!sameRows(image, 1, 2, right, right.of(image, 0)));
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

test {
    std.testing.refAllDecls(@This());
}
