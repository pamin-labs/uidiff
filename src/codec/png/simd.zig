//! Vector widths for PNG byte kernels.
const std = @import("std");
const format = @import("png_format");

/// Fixed block width for RGB packing, expansion, and the unfilter carry shuffle.
pub const scanline_bytes = 16;
/// RGB bytes in one block of `scanline_bytes` RGBA bytes: what RGB packing
/// writes and expansion reads per block.
pub const rgb_block_bytes = @divExact(scanline_bytes, format.Color.rgba.samples()) * format.Color.rgb.samples();
/// Native width for independent encoder byte operations.
pub const byte_lanes = std.simd.suggestVectorLength(u8) orelse scanline_bytes;

test {
    std.testing.refAllDecls(@This());
}
