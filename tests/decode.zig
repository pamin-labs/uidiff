//! Decodes the committed fixtures through the public API: every format, every
//! allocation failure, and headers past the image bounds.
const std = @import("std");
const uidiff = @import("uidiff");
const canvas = @import("uidiff_testing").canvas;
const png_format = @import("png_format");
const fixtures = @import("fixtures");
const testing = std.testing;

fn decodeSamples(allocator: std.mem.Allocator) !void {
    inline for (comptime std.meta.tags(fixtures.Format)) |format| {
        const bytes = try fixtures.readSample(format);
        defer testing.allocator.free(bytes);
        var decoded = try uidiff.decode(allocator, bytes, uidiff.max_decode_bytes);
        defer decoded.deinit();
        try testing.expectEqual(uidiff.Size{ .width = fixtures.blank.deviceWidth(), .height = fixtures.blank.deviceHeight() }, decoded.image.size());
        for (decoded.image.pixels) |pixel| try testing.expectEqual(canvas.white, pixel);
    }
}

test "PNG, JPEG and WebP decode to opaque RGBA8 through the given allocator" {
    try decodeSamples(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, decodeSamples, .{});
}

test "a decode budget below the decoded pixels refuses every format" {
    inline for (comptime std.meta.tags(fixtures.Format)) |format| {
        const bytes = try fixtures.readSample(format);
        defer testing.allocator.free(bytes);
        const pixels = fixtures.blank.deviceWidth() * fixtures.blank.deviceHeight();
        try testing.expectError(error.ImageTooLarge, uidiff.decode(testing.allocator, bytes, pixels * @sizeOf(uidiff.Pixel) - 1));
    }
}

test "JPEG profile pixels match on scalar and SIMD builds" {
    inline for (fixtures.jpeg.profiles) |profile| {
        errdefer std.debug.print("JPEG profile: {s}\n", .{profile.name});
        var decoded = try uidiff.decode(testing.allocator, profile.encoded(), uidiff.max_decode_bytes);
        defer decoded.deinit();
        try testing.expectEqual(uidiff.Size{ .width = fixtures.jpeg.width, .height = fixtures.jpeg.height }, decoded.image.size());
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(std.mem.sliceAsBytes(decoded.image.pixels), &digest, .{});
        try testing.expectEqualStrings(profile.rgba_sha256, &std.fmt.bytesToHex(digest, .lower));
    }
}

test "PNG header rejects oversized dimensions before pixel data is needed" {
    const bytes = try fixtures.readSample(.png);
    defer testing.allocator.free(bytes);
    // The IDAT marker allows stb to finish the probe without seeing compressed pixels.
    const probe_bytes = png_format.header_end + png_format.chunk_prefix;
    var header = bytes[0..probe_bytes].*;
    const side = @min(uidiff.max_extent, std.math.sqrt(uidiff.max_pixels));
    for ([_][2]u32{ .{ side, @divFloor(uidiff.max_pixels, side) + 1 }, .{ uidiff.max_extent + 1, 1 }, .{ 1, uidiff.max_extent + 1 } }) |size| {
        var fields = png_format.Ihdr.read(&header).?;
        fields.width = size[0];
        fields.height = size[1];
        png_format.rewriteHeader(header[0..png_format.header_end], fields);
        try testing.expectError(error.ImageTooLarge, uidiff.decode(testing.allocator, &header, uidiff.max_decode_bytes));
    }
}

test "a JPEG frame outside the image limits is refused" {
    // SOI and a baseline SOF with representable 16-bit dimensions.
    var header = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x00\x00\x00\x01\x01\x11\x00".*;
    const tall = std.math.maxInt(u16);
    const cases = [_]struct { width: u16, height: u16, expected: uidiff.DecodeError }{
        .{ .width = @intCast(@divFloor(uidiff.max_pixels, tall) + 1), .height = tall, .expected = error.ImageTooLarge },
        .{ .width = 0, .height = 1, .expected = error.InvalidImage },
        .{ .width = 1, .height = 0, .expected = error.InvalidImage },
    };
    for (cases) |case| {
        std.mem.writeInt(u16, header[7..9], case.height, .big);
        std.mem.writeInt(u16, header[9..11], case.width, .big);
        try testing.expectError(case.expected, uidiff.decode(testing.allocator, &header, uidiff.max_decode_bytes));
    }
}

test "a 16-bit header past the decode budget is refused before decoding" {
    inline for (fixtures.claims) |claim| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, claim.path(), testing.allocator, .limited(fixtures.max_sample_bytes));
        defer testing.allocator.free(bytes);
        try testing.expectError(error.ImageTooLarge, uidiff.decode(testing.allocator, bytes, uidiff.max_decode_bytes));
    }
}

test "WebP header rejects dimensions beyond the RGBA8 cap" {
    const oversized = try fixtures.readSample(.webp);
    defer testing.allocator.free(oversized);
    // VP8L stores width minus one and height minus one in adjacent 14-bit fields.
    const dimension_bits = 14;
    const width: u32 = 1 << dimension_bits;
    const height_minus_one: u32 = @divFloor(uidiff.max_pixels, width);
    std.mem.writeInt(u32, oversized[21..25], (width - 1) | (height_minus_one << dimension_bits), .little);
    try testing.expectError(error.ImageTooLarge, uidiff.decode(testing.allocator, oversized, uidiff.max_decode_bytes));
}

test "file comparison honors the lower decode budget in every format" {
    const output_bytes = fixtures.blank.deviceWidth() * fixtures.blank.deviceHeight() * @sizeOf(uidiff.Pixel);
    inline for (comptime std.meta.tags(fixtures.Format)) |format| {
        const path = comptime fixtures.blank.path(.before, format);
        var diagnostics: uidiff.Diagnostics = .{};
        try testing.expectError(error.ImageTooLarge, uidiff.compareFiles(testing.io, testing.allocator, .{ .before = path, .after = path }, .{ .max_decode_bytes = output_bytes }, &diagnostics));
        try testing.expectEqualStrings(path, diagnostics.path.?);
    }
}

test {
    std.testing.refAllDecls(@This());
}
