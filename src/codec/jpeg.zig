//! Probes JPEG frames and runs the bounded 8-bit libjpeg-turbo decoder.
const std = @import("std");
const c = @import("jpeg_c");
const memory = @import("codec_memory");
const types = @import("types.zig");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const Pixel = value.Pixel;
const Size = value.Size;
const Header = types.Header;

/// Malformed input or a refusal from the codec memory budget.
pub const DecodeError = memory.Error;

const Decode = struct {
    bytes: []const u8,
    length: c_ulong,
    size: Size,
    pixels: ?[]Pixel = null,
};

/// A pixel's samples as one vector.
const Bytes = @Vector(@sizeOf(Pixel), u8);

// Limit progressive scans to keep bounded-memory decoding bounded in work.
const max_scans = 500;
const coverage_rounding_bias = 128;
const coverage_bits = 8;
const soi = "\xff\xd8";
const marker_prefix = 0xff;
const first_scan = 0xda;
const end_of_image = 0xd9;
const baseline_frame = 0xc0;
const extended_frame = 0xc1;
const progressive_frame = 0xc2;
const lossless_frame = 0xc3;
const differential_frame_first = 0xc5;
const differential_frame_last = 0xc7;
const arithmetic_frame_first = 0xc9;
const arithmetic_frame_last = 0xcb;
const differential_arithmetic_frame_first = 0xcd;
const differential_arithmetic_frame_last = 0xcf;
const sample_precision = 8;
const precision_offset = @sizeOf(u16);
const height_offset = precision_offset + @sizeOf(u8);
const width_offset = height_offset + @sizeOf(u16);
const minimum_frame_length = width_offset + @sizeOf(u16) + @sizeOf(u8);

/// Recognizes the JPEG start-of-image marker.
pub fn matches(prefix: []const u8) bool {
    return std.mem.startsWith(u8, prefix, soi);
}

/// Reads dimensions without starting entropy decode or allocating the image.
/// The registry refuses an empty axis with the other image limits.
pub fn probe(bytes: []const u8) DecodeError!Header {
    if (!matches(bytes)) return error.InvalidImage;
    var offset: usize = soi.len;
    while (offset < bytes.len and bytes[offset] == marker_prefix) {
        while (offset < bytes.len and bytes[offset] == marker_prefix) offset += 1;
        if (bytes.len - offset < 1 + @sizeOf(u16)) break;
        const marker = bytes[offset];
        offset += 1;
        if (marker == first_scan or marker == end_of_image) break;
        const len = std.mem.readInt(u16, bytes[offset..][0..2], .big);
        if (len < @sizeOf(u16) or len > bytes.len - offset) break;
        switch (marker) {
            baseline_frame, extended_frame, progressive_frame => {
                // The trimmed C decoder has no dispatch for wider samples.
                if (len < minimum_frame_length or bytes[offset + precision_offset] != sample_precision) return error.InvalidImage;
                const height: usize = std.mem.readInt(u16, bytes[offset + height_offset ..][0..@sizeOf(u16)], .big);
                const width: usize = std.mem.readInt(u16, bytes[offset + width_offset ..][0..@sizeOf(u16)], .big);
                return .{ .size = .{ .width = width, .height = height } };
            },
            lossless_frame,
            differential_frame_first...differential_frame_last,
            arithmetic_frame_first...arithmetic_frame_last,
            differential_arithmetic_frame_first...differential_arithmetic_frame_last,
            => return error.InvalidImage,
            else => offset += len,
        }
    }
    return error.InvalidImage;
}

/// Decodes RGBA8 with the size and budget_bytes validated by the codec registry.
/// The caller frees the returned codec block with memory.freeBlock.
pub fn decode(allocator: Allocator, bytes: []const u8, header: Header, budget_bytes: usize) DecodeError![]Pixel {
    const length = std.math.cast(c_ulong, bytes.len) orelse return error.ImageTooLarge;
    memory.begin(allocator, budget_bytes);
    defer memory.end();
    var run: Decode = .{ .bytes = bytes, .length = length, .size = header.size };
    var decoder = std.mem.zeroes(c.jpeg_decompress_struct);
    if (c.uidiff_jpeg_guard(&decoder, decodeRows, &run) == 0) {
        if (run.pixels) |pixels| memory.uidiff_codec_free(pixels.ptr);
        return memory.failure();
    }
    return run.pixels orelse error.InvalidImage;
}

fn decodeRows(pointer: c.j_decompress_ptr, context: ?*anyopaque) callconv(.c) c_int {
    // Only the guard calls this callback, with a live decoder and caller-owned
    // Decode. A libjpeg error may jump out, so the callback owns no cleanup.
    const run: *Decode = @ptrCast(@alignCast(context));
    const decoder: *c.jpeg_decompress_struct = pointer;
    c.jpeg_CreateDecompress(decoder, c.JPEG_LIB_VERSION, @sizeOf(c.jpeg_decompress_struct));
    c.jpeg_mem_src(decoder, run.bytes.ptr, run.length);
    if (c.jpeg_read_header(decoder, c.TRUE) != c.JPEG_HEADER_OK or
        decoder.data_precision != sample_precision or
        decoder.image_width != run.size.width or decoder.image_height != run.size.height) return 0;

    var progress = std.mem.zeroes(c.jpeg_progress_mgr);
    progress.progress_monitor = limitScans;
    if (c.jpeg_has_multiple_scans(decoder) != 0) decoder.progress = &progress;
    const cmyk = decoder.jpeg_color_space == c.JCS_CMYK or decoder.jpeg_color_space == c.JCS_YCCK;
    decoder.out_color_space = if (cmyk) c.JCS_CMYK else c.JCS_EXT_RGBA;
    decoder.dct_method = c.JDCT_ISLOW;
    decoder.do_fancy_upsampling = c.TRUE;
    if (c.jpeg_start_decompress(decoder) == 0 or decoder.output_components != @sizeOf(Pixel) or
        decoder.output_width != run.size.width or decoder.output_height != run.size.height) return 0;
    // Unbuffered startup consumes all input scans of a multi-scan image.
    decoder.progress = null;

    // libjpeg initializes every scanline before successful completion.
    const bytes = memory.allocBytes(types.pixelBytes(run.size)) orelse return 0;
    const pixels = std.mem.bytesAsSlice(Pixel, bytes);
    run.pixels = pixels;
    // Adobe writes CMYK inverted, the form convertCmyk multiplies; plain CMYK
    // samples are complemented first.
    const ink_mask: u8 = if (decoder.saw_Adobe_marker != 0) 0 else 0xff;
    while (decoder.output_scanline < run.size.height) {
        const row = pixels[@as(usize, decoder.output_scanline) * run.size.width ..][0..run.size.width];
        var samples: c.JSAMPROW = std.mem.sliceAsBytes(row).ptr;
        if (c.jpeg_read_scanlines(decoder, &samples, 1) != 1) return 0;
        if (cmyk) convertCmyk(row, ink_mask);
    }
    return @intFromBool(c.jpeg_finish_decompress(decoder) != 0);
}

fn limitScans(common: c.j_common_ptr) callconv(.c) void {
    // This monitor is installed exclusively on the decompressor.
    const decoder: c.j_decompress_ptr = @ptrCast(@alignCast(common));
    if (decoder.*.input_scan_number > max_scans) c.uidiff_jpeg_fail(common);
}

/// Converts a row of CMYK samples to opaque RGBA in place: each sample is
/// XORed with `ink_mask`, then multiplied by the masked K sample and scaled
/// back to 0-255.
fn convertCmyk(row: []Pixel, ink_mask: u8) void {
    const Words = @Vector(@sizeOf(Pixel), u32);
    for (row) |*pixel| {
        const samples: Bytes = pixel.*;
        const ink: Words = @intCast(samples ^ @as(Bytes, @splat(ink_mask)));
        // Widen before arithmetic so every intermediate fits in a lane.
        const partial = ink * @as(Words, @splat(ink[3])) + @as(Words, @splat(coverage_rounding_bias));
        const rounded = (partial + (partial >> @splat(coverage_bits))) >> @splat(coverage_bits);
        const rgb: Bytes = @intCast(rounded);
        pixel.* = @shuffle(u8, rgb, @as(Bytes, @splat(255)), @Vector(4, i32){ 0, 1, 2, -1 });
    }
}

fn checkGray(allocator: Allocator, encoded: []const u8) !void {
    const header = try probe(encoded);
    const pixels = try decode(allocator, encoded, header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(pixels.ptr));
    try std.testing.expectEqualSlices(value.Pixel, &.{.{ 128, 128, 128, 255 }}, pixels);
}

test "8-bit grayscale decodes to opaque RGBA and releases partial allocations" {
    const jpeg = @import("../testing/jpeg.zig");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkGray, .{@as([]const u8, &jpeg.gray)});
}

test "only complete 8-bit Huffman frame headers are accepted" {
    const jpeg = @import("../testing/jpeg.zig");
    var header = jpeg.header(.progressive, 2, 1);
    try std.testing.expectEqual(Size{ .width = 2, .height = 1 }, (try probe(&header)).size);
    try std.testing.expectError(error.InvalidImage, probe(header[0 .. header.len - 1]));
    // The frame segment follows the start-of-image marker: its marker prefix,
    // its marker, then the length that the field offsets count from.
    const marker_index = soi.len + @sizeOf(u8);
    const precision_index = marker_index + @sizeOf(u8) + precision_offset;
    header[precision_index] = 12;
    try std.testing.expectError(error.InvalidImage, probe(&header));
    header[precision_index] = sample_precision;
    const supported = header;
    const refused = [_][2]u8{
        .{ lossless_frame, lossless_frame },
        .{ differential_frame_first, differential_frame_last },
        .{ arithmetic_frame_first, arithmetic_frame_last },
        .{ differential_arithmetic_frame_first, differential_arithmetic_frame_last },
    };
    for (refused) |markers| {
        for (markers[0]..markers[1] + 1) |marker| {
            header[marker_index] = @intCast(marker);
            try std.testing.expectError(error.InvalidImage, probe(&(header ++ supported[soi.len..].*)));
        }
    }
}

test "JPEG warnings reject truncated sequential and progressive streams" {
    const jpeg = @import("../testing/jpeg.zig");
    const allocator = std.testing.allocator;
    const progressive = jpeg.progressive(2);
    for ([_][]const u8{ &jpeg.gray, &progressive }) |complete| {
        const bytes = complete[0 .. complete.len - jpeg.eoi.len];
        const header = try probe(bytes);
        try std.testing.expectError(error.InvalidImage, decode(allocator, bytes, header, value.max_decode_bytes));
        try checkGray(allocator, &jpeg.gray);
    }
}

test "JPEG progressive scan limit accepts the boundary and rejects the next scan" {
    const jpeg = @import("../testing/jpeg.zig");
    const allocator = std.testing.allocator;
    const at_limit = jpeg.progressive(max_scans);
    const header = try probe(&at_limit);
    const pixels = try decode(allocator, &at_limit, header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(pixels.ptr));
    try std.testing.expectEqual(@as(usize, 1), pixels.len);

    const past_limit = jpeg.progressive(max_scans + 1);
    try std.testing.expectError(error.InvalidImage, decode(allocator, &past_limit, header, value.max_decode_bytes));
}

test "JPEG rejects header mismatch before allocating output" {
    const jpeg = @import("../testing/jpeg.zig");
    var scratch: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const header: Header = .{ .size = .{ .width = 512, .height = 512 } };
    try std.testing.expectError(error.InvalidImage, decode(fixed.allocator(), &jpeg.gray, header, value.max_decode_bytes));
}

test "plain CMYK converts as the complement of Adobe CMYK" {
    const adobe = [_]Pixel{ .{ 255, 255, 255, 255 }, .{ 0, 255, 255, 255 }, .{ 200, 100, 50, 128 } };
    var converted = adobe;
    convertCmyk(&converted, 0);
    try std.testing.expectEqual(Pixel{ 255, 255, 255, 255 }, converted[0]);
    try std.testing.expectEqual(Pixel{ 0, 255, 255, 255 }, converted[1]);
    try std.testing.expectEqual(Pixel{ 100, 50, 25, 255 }, converted[2]);
    var plain: [adobe.len]Pixel = undefined;
    for (&plain, adobe) |*sample, inverted| sample.* = ~@as(Bytes, inverted);
    convertCmyk(&plain, 0xff);
    try std.testing.expectEqualSlices(Pixel, &converted, &plain);
}

test {
    std.testing.refAllDecls(@This());
}
