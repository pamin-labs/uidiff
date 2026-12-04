//! An image's full column range, a pair's common columns and a rectangle's
//! columns, rows that repeat across a column range, bands of one paint, and
//! the pixel kernels: equality and the first or last difference of a run, a
//! 64-byte block and one vector step.
const std = @import("std");
const value = @import("../value.zig");
const Image = value.Image;
const Pixel = value.Pixel;
const ColumnRange = value.ColumnRange;
const lanes = value.pixel_lanes;

/// The pixel of a run a difference scan starts from.
const From = enum { first, last };

/// Sixteen packed RGBA pixels are 64 bytes.
const block_pixels = 16;

/// Compares packed RGBA runs without reading past either slice. Out of line
/// because inlining measured larger on every target but aarch64 macOS with
/// Zig 0.17.1; see PR #105.
pub noinline fn sameRun(a: []const Pixel, b: []const Pixel) bool {
    return a.len == b.len and findDiff(.first, a, b) == null;
}

/// Finds the index nearest the first or last pixel where two runs differ.
/// Scans whole blocks, then vector steps, then single pixels, all from that
/// pixel. Asserts both runs have equal length.
pub fn findDiff(comptime from: From, a: []const Pixel, b: []const Pixel) ?usize {
    std.debug.assert(a.len == b.len);
    var remaining = a.len;
    while (remaining >= block_pixels) : (remaining -= block_pixels) {
        const x = next(from, a.len, remaining, block_pixels);
        if (!sameBlock(a[x..][0..block_pixels], b[x..][0..block_pixels])) break;
    }
    while (remaining >= lanes) : (remaining -= lanes) {
        const x = next(from, a.len, remaining, lanes);
        if (!sameLanes(loadLanes(a[x..][0..lanes]), b[x..][0..lanes])) break;
    }
    while (remaining > 0) : (remaining -= 1) {
        const x = next(from, a.len, remaining, 1);
        if (!value.samePixel(a[x], b[x])) return x;
    }
    return null;
}

/// Gives every column of the image as one range.
pub fn fullWidth(image: Image) ColumnRange {
    return .{ .x = 0, .width = image.width };
}

/// Gives the columns both images of the pair hold as one range.
pub fn commonColumns(pair: value.Pair) ColumnRange {
    return .{ .x = 0, .width = pair.common().width };
}

/// Gives the columns a whole-pixel rectangle covers as one range.
pub fn columnsOf(rect: value.PixelRect) ColumnRange {
    return .{ .x = rect.x, .width = rect.width };
}

/// Reports whether rows [y, y + height) of a valid image all show `expected`
/// across the columns. Asserts the rows are within the image.
pub fn sameRows(image: Image, y: usize, height: usize, columns: ColumnRange, expected: []const Pixel) bool {
    std.debug.assert(y <= image.height);
    std.debug.assert(height <= image.height - y);
    for (y..y + height) |row| if (!sameRun(image.rowRun(row, columns), expected)) return false;
    return true;
}

/// Reports whether every row of a valid image repeats its first row across
/// the columns. Asserts the image has a row.
pub fn uniformRows(image: Image, columns: ColumnRange) bool {
    std.debug.assert(image.height > 0);
    return sameRows(image, 1, image.height - 1, columns, image.rowRun(0, columns));
}

/// Checks whether an entire band is filled with the same paint across the
/// columns. Asserts the band has a row and the columns are not empty.
pub fn blankBand(image: Image, y: usize, height: usize, columns: ColumnRange) bool {
    std.debug.assert(height > 0);
    std.debug.assert(columns.width > 0);
    const head = image.rowRun(y, columns);
    return sameRun(head[1..], head[0 .. head.len - 1]) and sameRows(image, y + 1, height - 1, columns, head);
}

/// Compares one vector step of packed pixels, already loaded as words, with
/// a block's pixels.
pub fn sameLanes(loaded: @Vector(lanes, u32), block: *const [lanes]Pixel) bool {
    return @reduce(.And, loaded == loadLanes(block));
}

/// Loads one vector step of packed pixels as 32-bit words.
pub fn loadLanes(block: *const [lanes]Pixel) @Vector(lanes, u32) {
    return @bitCast(block.*);
}

/// Compares one block of packed pixels with a single reduction.
fn sameBlock(a: *const [block_pixels]Pixel, b: *const [block_pixels]Pixel) bool {
    const va: @Vector(block_pixels, u32) = @bitCast(a.*);
    const vb: @Vector(block_pixels, u32) = @bitCast(b.*);
    return @reduce(.And, va == vb);
}

// The start of the next `count` pixels a scan from `from` reads, with
// `remaining` pixels of a run of length `len` not yet read.
fn next(comptime from: From, len: usize, remaining: usize, count: usize) usize {
    std.debug.assert(remaining <= len);
    std.debug.assert(count <= remaining);
    return if (from == .first) len - remaining else remaining - count;
}

test "sameLanes compares every lane" {
    const block: [value.pixel_lanes]Pixel = @splat(.{ 9, 9, 9, 9 });
    try std.testing.expect(sameLanes(loadLanes(&block), &block));
    var other = block;
    other[value.pixel_lanes - 1][0] = 8;
    try std.testing.expect(!sameLanes(loadLanes(&block), &other));
}

test "findDiff finds the difference nearest each end in every tier" {
    const original: [2 * block_pixels + lanes + 3]Pixel = @splat(.{ 13, 27, 92, 255 });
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

test "row views compare only their columns and rows" {
    var pixels: [4 * 3]Pixel = @splat(.{ 1, 2, 3, 255 });
    pixels[2 * 4 + 3] = .{ 9, 9, 9, 255 };
    const image: Image = .{ .width = 4, .height = 3, .pixels = &pixels };
    const left: ColumnRange = .{ .x = 0, .width = 3 };
    const right: ColumnRange = .{ .x = 1, .width = 3 };
    try std.testing.expect(uniformRows(image, left));
    try std.testing.expect(!uniformRows(image, right));
    try std.testing.expect(sameRows(image, 1, 1, right, image.rowRun(0, right)));
    try std.testing.expect(!sameRows(image, 1, 2, right, image.rowRun(0, right)));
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
