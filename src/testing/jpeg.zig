//! Procedural one-pixel JPEGs for the bridge's warning and scan-limit tests.
const std = @import("std");

/// Frame markers used by the baseline and progressive fixtures.
pub const Frame = enum(u8) { baseline = 0xc0, progressive = 0xc2 };

/// Start-of-image marker.
pub const soi = "\xff\xd8".*;
/// End-of-image marker.
pub const eoi = "\xff\xd9".*;
/// A single grayscale block with one Huffman code each for DC zero and EOB.
pub const gray = frame(.baseline) ++ startOfScan(0, coefficient_count - 1, 0, 0x3f) ++ eoi;
/// `gray` cut before its end-of-image marker.
pub const truncated_gray = gray[0 .. gray.len - eoi.len];

const scan_bytes = 11;
const most_significant_bit = 13;
const bit_planes = most_significant_bit + 1;
const coefficient_count = 64;
const start_of_frame_bytes = 13;
const quantization_segment = "\xff\xdb\x00\x43\x00".* ++ @as([coefficient_count]u8, @splat(1));
const huffman_tail: [16]u8 = @splat(0);
const huffman_segment = "\xff\xc4\x00\x26\x00\x01".* ++ huffman_tail ++ "\x10\x01".* ++ huffman_tail;
const frame_bytes = soi.len + quantization_segment.len + start_of_frame_bytes + huffman_segment.len;
const progressive_header = frame(.progressive);

/// Builds the common quantization and Huffman tables for a one-block frame.
pub fn frame(kind: Frame) [frame_bytes]u8 {
    return soi ++ quantization_segment ++ startOfFrame(kind, 1, 1) ++ huffman_segment;
}

/// A start-of-frame segment for one 8-bit grayscale component of the given
/// size, sampled 1×1 with quantization table 0.
pub fn startOfFrame(kind: Frame, width: u16, height: u16) [start_of_frame_bytes]u8 {
    var segment = [_]u8{ 0xff, @backingInt(kind), 0x00, 0x0b, 0x08, 0, 0, 0, 0, 0x01, 0x01, 0x11, 0x00 };
    std.mem.writeInt(u16, segment[5..7], height, .big);
    std.mem.writeInt(u16, segment[7..9], width, .big);
    return segment;
}

/// A start-of-scan segment for the one grayscale component with Huffman
/// tables 0, over coefficients first through last with the given successive
/// approximation bits, followed by one byte of entropy-coded data.
pub fn startOfScan(first: u8, last: u8, approximation: u8, data: u8) [scan_bytes]u8 {
    return .{ 0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, first, last, approximation, data };
}

/// A start-of-image marker and a start-of-frame segment, the least a
/// header probe reads.
pub fn header(kind: Frame, width: u16, height: u16) [soi.len + start_of_frame_bytes]u8 {
    return soi ++ startOfFrame(kind, width, height);
}

/// A 1×1 progressive frame whose scans each send one bit plane of one zero
/// coefficient, for the scan-limit cases.
pub fn progressive(comptime scans: usize) [progressive_header.len + scans * scan_bytes + eoi.len]u8 {
    comptime std.debug.assert(scans <= coefficient_count * bit_planes);
    var bytes: [progressive_header.len + scans * scan_bytes + eoi.len]u8 = undefined;
    @memcpy(bytes[0..progressive_header.len], &progressive_header);
    for (0..scans) |index| {
        const coefficient: u8 = @intCast(@divFloor(index, bit_planes));
        const low: u8 = @intCast(most_significant_bit - index % bit_planes);
        const high = if (low == most_significant_bit) 0 else low + 1;
        const start = progressive_header.len + index * scan_bytes;
        // The only Huffman symbol (or DC refinement bit) is zero; pad with ones.
        bytes[start..][0..scan_bytes].* = startOfScan(coefficient, coefficient, high << 4 | low, 0x7f);
    }
    @memcpy(bytes[bytes.len - eoi.len ..], &eoi);
    return bytes;
}

test {
    std.testing.refAllDecls(@This());
}
