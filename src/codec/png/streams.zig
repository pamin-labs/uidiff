//! Writes the synthetic PNG streams of the decoder's tests and builds the
//! encoder's strip-test image. Only test declarations import it.
const std = @import("std");
const zlib = @import("zlib.zig");
const value = @import("../../value.zig");
const png_format = @import("png_format");
const stb = @import("stb.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Validated dimensions of the one-pixel RGB fixture.
pub const single_rgb_header: stb.Header = .{ .size = .{ .width = 1, .height = 1 }, .sample_bytes = 1 };
/// Expected opaque pixel in the one-pixel RGB fixture.
pub const single_rgb_pixel: value.Pixel = .{ 23, 57, 91, 255 };
/// The size of stripImage, whose encoded rows reach the encoder's strip
/// threshold opaque or not, as an encoder test checks.
pub const strip_size: value.Size = .{ .width = 1291, .height = 1633 };

/// Builds the one-pixel RGB fixture. The caller owns the output writer.
pub fn singleRgbPng(allocator: Allocator) zlib.CompressError!Writer.Allocating {
    var encoded: Writer.Allocating = .init(allocator);
    errdefer encoded.deinit();
    const r, const g, const b, _ = single_rgb_pixel;
    try writePng(allocator, &encoded.writer, single_rgb_header.size, .rgb, &.{ 0, r, g, b });
    return encoded;
}

/// Writes a complete PNG from already filtered rows.
pub fn writePng(allocator: Allocator, out: *Writer, size: value.Size, color: png_format.Color, filtered_rows: []const u8) zlib.CompressError!void {
    try writeHeader(out, size, color);
    try writeData(allocator, out, filtered_rows);
}

/// Writes the signature and an eight-bit, noninterlaced IHDR.
pub fn writeHeader(out: *Writer, size: value.Size, color: png_format.Color) zlib.CompressError!void {
    try png_format.writeHeader(zlib.chunk, out, @intCast(size.width), @intCast(size.height), color);
}

/// Compresses the given rows and terminates the PNG stream.
pub fn writeData(allocator: Allocator, out: *Writer, filtered_rows: []const u8) zlib.CompressError!void {
    var staging: [zlib.chunk_bytes]u8 = undefined;
    var backing = allocator;
    var deflater: zlib.Deflater = undefined;
    try deflater.init(&backing, out, &staging);
    defer deflater.deinit();
    try deflater.write(filtered_rows);
    try deflater.finish();
    try zlib.chunk(out, png_format.iend_type, "");
}

/// Applies each filter with a scalar reference predictor.
pub fn filterRows(color: png_format.Color, width: usize, filters: []const u8, raw: []const u8, filtered: []u8) void {
    const channels = color.samples();
    const row_bytes = width * channels;
    const filtered_row_bytes = png_format.filteredRowBytes(width, color);
    for (filters, 0..) |filter_byte, y| {
        const row = filtered[y * filtered_row_bytes ..][0..filtered_row_bytes];
        row[0] = filter_byte;
        for (row[1..], 0..) |*out, x| {
            const at = y * row_bytes + x;
            const left = if (x >= channels) raw[at - channels] else 0;
            const above = if (y > 0) raw[at - row_bytes] else 0;
            const diagonal = if (x >= channels and y > 0) raw[at - row_bytes - channels] else 0;
            const predicted: u8 = switch (std.enums.fromInt(png_format.Filter, filter_byte) orelse .none) {
                .sub => left,
                .up => above,
                .average => @intCast(@divFloor(@as(u16, left) + above, 2)),
                .paeth => @intCast(png_format.paeth(left, above, diagonal)),
                .none => 0,
            };
            out.* = raw[at] -% predicted;
        }
    }
}

/// Borrows the compressed bytes from an IDAT chunk.
pub fn firstIdat(idat: []const u8) []const u8 {
    var chunks: png_format.Chunks = .{ .remaining = idat };
    const chunk = chunks.next() orelse unreachable; // The test just wrote this chunk.
    std.debug.assert(std.mem.eql(u8, &chunk.kind, png_format.idat_type));
    return chunk.data;
}

/// Writes the same compressed bytes across separate IDAT chunks.
pub fn splitIdat(out: *Writer, prefix: []const u8, data: []const u8, at: usize) zlib.CompressError!void {
    try out.writeAll(prefix);
    try zlib.chunk(out, png_format.idat_type, data[0..at]);
    try zlib.chunk(out, png_format.idat_type, "");
    try zlib.chunk(out, png_format.idat_type, data[at..]);
    try zlib.chunk(out, png_format.iend_type, "");
}

/// A sheet of strip_size, patterned so its rows differ. The caller owns the
/// pixels.
pub fn stripImage(allocator: Allocator, alpha: u8) Allocator.Error!value.Image {
    const width = strip_size.width;
    const pixels = try allocator.alloc(value.Pixel, width * strip_size.height);
    for (pixels, 0..) |*pixel, i| pixel.* = .{ @intCast(i % 251), @intCast(@divFloor(i, width) % 199), @intCast(i % 149), alpha };
    return .{ .width = width, .height = strip_size.height, .pixels = pixels };
}

test {
    std.testing.refAllDecls(@This());
}
