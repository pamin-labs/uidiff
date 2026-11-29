//! Pixel equality kernels: one pixel, a run, a 64-byte block and one vector step.
const std = @import("std");
const value = @import("../value.zig");
const Pixel = value.Pixel;

/// Sixteen packed RGBA pixels are 64 bytes.
pub const block_pixels = 16;

/// Compares all four channels at once.
pub fn same(a: Pixel, b: Pixel) bool {
    return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
}

/// Compares packed RGBA runs without reading past either slice.
pub noinline fn sameRun(a: []const Pixel, b: []const Pixel) bool {
    if (a.len != b.len) return false;
    const end = a.len - a.len % block_pixels;
    var x: usize = 0;
    while (x < end) : (x += block_pixels) if (!sameBlock(a[x..][0..block_pixels], b[x..][0..block_pixels])) return false;
    return std.mem.eql(u8, std.mem.sliceAsBytes(a[end..]), std.mem.sliceAsBytes(b[end..]));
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

test "same compares every channel" {
    try std.testing.expect(same(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 4 }));
    try std.testing.expect(!same(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 5 }));
    const block: [value.pixel_lanes]Pixel = @splat(.{ 9, 9, 9, 9 });
    try std.testing.expect(sameLanes(load(&block), &block));
    var other = block;
    other[value.pixel_lanes - 1][0] = 8;
    try std.testing.expect(!sameLanes(load(&block), &other));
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
