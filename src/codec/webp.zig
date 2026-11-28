//! Binds the WebP decoder and budgets its output and scratch allocations.
const std = @import("std");
const c = @import("webp_c");
const memory = @import("codec_memory");
const types = @import("types.zig");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const Pixel = value.Pixel;
const Size = value.Size;
const Header = types.Header;

/// Malformed or unsupported input, an exceeded budget, or a failed allocation.
pub const DecodeError = memory.Error || error{UnsupportedImageFormat};

const riff = "RIFF";
const webp = "WEBP";
const form_offset = riff.len + @sizeOf(u32);
const form_end = form_offset + webp.len;

/// Recognizes the WebP RIFF form.
pub fn matches(prefix: []const u8) bool {
    return prefix.len >= form_end and std.mem.eql(u8, prefix[0..riff.len], riff) and std.mem.eql(u8, prefix[form_offset..form_end], webp);
}

/// Probes the WebP image without allocating decoded pixels.
pub fn probe(_: Allocator, bytes: []const u8, _: usize) DecodeError!Header {
    return .{ .size = try dimensions(bytes) };
}

/// Decodes using the validated size in the header.
pub fn decode(allocator: Allocator, bytes: []const u8, header: Header, cap: usize) DecodeError![]Pixel {
    return load(allocator, bytes, header.size, cap);
}

/// Decodes RGBA8 pixels of a probed size. Assumes size.pixelCount() is not
/// null and asserts the pixels fit cap, as the codec registry checked. The
/// caller owns the returned codec block and frees it with memory.freeBlock.
fn load(allocator: Allocator, bytes: []const u8, size: Size, cap: usize) DecodeError![]Pixel {
    const count = size.width * size.height;
    const output_bytes = count * @sizeOf(Pixel);
    std.debug.assert(output_bytes <= cap);
    // WebPDecodeRGBAInto writes every byte on success. Failure releases the
    // block before it escapes. The output is charged against cap above, so
    // it is allocated outside the decoder's scratch budget.
    const out = memory.allocBlock(allocator, output_bytes) orelse return error.OutOfMemory;
    errdefer memory.freeBlock(out.ptr);
    const pixels = std.mem.bytesAsSlice(Pixel, out);
    // The stride is at most the pixel cap's row width in bytes, which fits c_int.
    const stride: c_int = @intCast(size.width * @sizeOf(Pixel));
    // libwebp checks that the bitstream's dimensions fit the buffer and stride.
    memory.begin(allocator, cap - output_bytes);
    defer memory.end();
    // The shipped decoder is built for RGBA output only (addWebpRgbaOutput
    // in build/codecs.zig), so this must stay an RGBA entry point.
    if (c.WebPDecodeRGBAInto(bytes.ptr, bytes.len, out.ptr, out.len, stride) == null) return memory.failure();
    return pixels;
}

/// Returns dimensions without decoding the pixels.
fn dimensions(bytes: []const u8) (value.Image.Invalid || error{UnsupportedImageFormat})!Size {
    var features: c.WebPBitstreamFeatures = undefined;
    if (c.WebPGetFeatures(bytes.ptr, bytes.len, &features) != c.VP8_STATUS_OK) return error.InvalidImage;
    if (features.has_animation != 0) return error.UnsupportedImageFormat;
    return types.fromC(features.width, features.height);
}

test "a RIFF header without a WebP image is rejected" {
    try std.testing.expectError(error.InvalidImage, dimensions("RIFF\x04\x00\x00\x00WEBP"));
}

test "the animated WebP flag is rejected as unsupported" {
    const animated = "RIFF\x16\x00\x00\x00WEBP" ++
        "VP8X\x0a\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    try std.testing.expectError(error.UnsupportedImageFormat, probe(std.testing.allocator, animated, value.max_decode_bytes));
}

test {
    std.testing.refAllDecls(@This());
}
