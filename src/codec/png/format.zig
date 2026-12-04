//! PNG headers, chunk framing, and scanline filter definitions.
const std = @import("std");

/// The tag and payload of a complete PNG chunk.
pub const Chunk = struct {
    kind: [4]u8,
    data: []const u8,
};

/// Walks a PNG chunk stream. A partial chunk leaves the remainder intact.
pub const Chunks = struct {
    remaining: []const u8,

    /// Returns the next complete chunk and moves past its CRC, or null at
    /// the end or before a partial chunk. The CRC is not checked.
    // Inlining this cursor measured smaller on aarch64-linux-musl with
    // Zig 0.17.1; see PR #5. Re-measure on a Zig upgrade.
    pub inline fn next(self: *Chunks) ?Chunk {
        const bytes = self.remaining;
        if (bytes.len < chunk_overhead) return null;
        const length: usize = readU32(bytes, 0);
        if (length > bytes.len - chunk_overhead) return null;
        const payload = bytes[chunk_prefix..];
        // The length check leaves room for the stored checksum.
        self.remaining = payload[length +% @sizeOf(u32) ..];
        return .{ .kind = bytes[@sizeOf(u32)..chunk_prefix].*, .data = payload[0..length] };
    }
};

/// The fields of IHDR, the mandatory first chunk.
pub const Ihdr = struct {
    width: u32,
    height: u32,
    depth: u8,
    /// The color type byte, which may name a type outside Color.
    color: u8,
    compression_method: u8,
    filter_method: u8,
    interlace_method: u8,

    /// Reads the IHDR that follows the signature, or returns null when bytes
    /// do not start with the signature and a complete IHDR.
    pub fn read(bytes: []const u8) ?Ihdr {
        if (bytes.len < header_bytes or !std.mem.startsWith(u8, bytes, header_prefix)) return null;
        const depth, const color, const compression_method, const filter_method, const interlace_method = bytes[profile_offset..header_bytes].*;
        return .{
            .width = readU32(bytes, dimensions_offset),
            .height = readU32(bytes, dimensions_offset + @sizeOf(u32)),
            .depth = depth,
            .color = color,
            .compression_method = compression_method,
            .filter_method = filter_method,
            .interlace_method = interlace_method,
        };
    }

    /// Returns the chunk's data bytes, without framing or CRC.
    pub fn data(self: Ihdr) [header_data_bytes]u8 {
        var bytes: [header_data_bytes]u8 = undefined;
        writeDimensions(bytes[0..dimensions_bytes], self.width, self.height);
        bytes[dimensions_bytes..].* = .{ self.depth, self.color, self.compression_method, self.filter_method, self.interlace_method };
        return bytes;
    }
};

/// The color types used by the PNG codec.
pub const Color = enum(u8) {
    gray = 0,
    rgb = 2,
    indexed = 3,
    gray_alpha = 4,
    rgba = 6,

    /// Samples per pixel in a scanline of this color type.
    pub fn samples(self: Color) usize {
        return switch (self) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

/// PNG scanline predictor, in its wire representation.
pub const Filter = enum(u8) { none, sub, up, average, paeth };

/// Marks a file as PNG, before its chunk framing.
pub const signature = "\x89PNG\r\n\x1a\n";
/// The mandatory first chunk's type.
const header_type = "IHDR";
/// The image data chunk tag.
pub const idat_type = "IDAT";
/// The image end chunk tag.
pub const iend_type = "IEND";
/// The palette chunk tag.
pub const plte_type = "PLTE";
/// A PLTE entry is one red, green and blue byte.
pub const palette_entry_bytes = 3;
/// An 8-bit sample indexes at most this many palette entries.
pub const max_palette_entries = 256;
/// The transparency chunk tag.
pub const trns_type = "tRNS";
/// The animation control chunk tag, which marks an APNG.
pub const actl_type = "acTL";
/// Number of data bytes in the first chunk.
const header_data_bytes = 13;
/// Signature, chunk length and chunk type before the header data.
pub const header_prefix = signature ++ [_]u8{ 0, 0, 0, header_data_bytes } ++ header_type;
/// Minimum prefix that includes the first chunk's data, excluding its CRC.
pub const header_bytes = header_prefix.len + header_data_bytes;
/// Offset of the big-endian 32-bit width and height.
const dimensions_offset = signature.len + @sizeOf(u32) + header_type.len;

/// First field after the two dimensions.
const profile_offset = dimensions_offset + dimensions_bytes;
/// Total bytes occupied by the width and height.
const dimensions_bytes = 2 * @sizeOf(u32);
/// Bits per sample in the streaming profiles.
pub const sample_depth = 8;
/// Offset of the first chunk after IHDR and its CRC.
pub const header_end = header_bytes + @sizeOf(u32);

/// Bytes occupied by a chunk length and tag.
pub const chunk_prefix = 2 * @sizeOf(u32);
const chunk_overhead = chunk_prefix + @sizeOf(u32);

/// Writes the signature and an eight-bit noninterlaced IHDR. The codec's
/// chunk writer supplies framing and the CRC implementation.
pub fn writeHeader(comptime writeChunk: anytype, out: *std.Io.Writer, width: u32, height: u32, color: Color) std.Io.Writer.Error!void {
    try out.writeAll(signature);
    const header: Ihdr = .{
        .width = width,
        .height = height,
        .depth = sample_depth,
        .color = @backingInt(color),
        .compression_method = 0,
        .filter_method = 0,
        .interlace_method = 0,
    };
    try writeChunk(out, header_type, &header.data());
}

/// Reports whether bytes are the signature and whole chunks, each carrying
/// the CRC of its type and data, with nothing after the last.
pub fn checksumsMatch(bytes: []const u8) bool {
    if (!std.mem.startsWith(u8, bytes, signature)) return false;
    var chunks: Chunks = .{ .remaining = bytes[signature.len..] };
    while (true) {
        const start = chunks.remaining;
        const chunk = chunks.next() orelse return chunks.remaining.len == 0;
        if (chunkCrc(start, chunk.data.len) != readU32(start, chunk_prefix + chunk.data.len)) return false;
    }
}

/// Writes fields over the IHDR that bytes start with, and its checksum, for
/// a test or fixture that patches a header.
pub fn rewriteHeader(bytes: *[header_end]u8, fields: Ihdr) void {
    bytes[dimensions_offset..header_bytes].* = fields.data();
    std.mem.writeInt(u32, bytes[header_bytes..header_end], chunkCrc(bytes[signature.len..], header_data_bytes), .big);
}

/// A filtered row's bytes: the filter byte and the row's samples.
pub fn filteredRowBytes(width: usize, color: Color) usize {
    return 1 + width * color.samples();
}

/// Chooses the nearest of three neighboring 8-bit samples widened to i16.
pub fn paeth(a: i16, b: i16, c: i16) i16 {
    const left = @abs(b - c);
    const top = @abs(a - c);
    const corner = @abs(a + b - c - c);
    return if (left <= @min(top, corner)) a else if (top <= corner) b else c;
}

/// Returns the CRC a chunk stores after its data: over its type and data,
/// from a chunk that starts at its length field.
fn chunkCrc(framed: []const u8, data_len: usize) u32 {
    return std.hash.Crc32.hash(framed[@sizeOf(u32) .. chunk_prefix + data_len]);
}

/// Writes the width and height fields of an IHDR.
fn writeDimensions(fields: *[dimensions_bytes]u8, width: u32, height: u32) void {
    std.mem.writeInt(u32, fields[0..@sizeOf(u32)], width, .big);
    std.mem.writeInt(u32, fields[@sizeOf(u32)..], height, .big);
}

/// Reads a big-endian PNG field at a previously bounded offset.
fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..@sizeOf(u32)], .big);
}
