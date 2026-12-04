//! Decodes PNG scanlines under a budget with the stb fallback.

const std = @import("std");
const zlib = @import("zlib.zig");
const value = @import("../../value.zig");
const png_format = @import("png_format");
const memory = @import("codec_memory");
const stb = @import("stb.zig");
const scanlines = @import("scanlines.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Profile = scanlines.Profile;

/// Malformed PNG bytes, a decode past the memory budget, or allocation failure.
pub const DecodeError = stb.DecodeError;
// The tests' filter cycle covers every PNG filter.
const filter_count = std.enums.values(png_format.Filter).len;

/// Decodes the probed dimensions through the scanline decoder within budget_bytes,
/// or, for input it leaves to stb, through stb within stb's budget.
pub fn decode(allocator: Allocator, bytes: []const u8, header: stb.Header, budget_bytes: usize) DecodeError![]value.Pixel {
    if (try loadStreaming(allocator, bytes, header, budget_bytes)) |pixels| return pixels;
    return stb.loadLegacy(allocator, bytes, header, budget_bytes);
}

/// Runs bounded scanline decoding, charging its pixels and scratch to budget_bytes.
/// Null requests the legacy fallback.
pub fn loadStreaming(allocator: Allocator, bytes: []const u8, header: stb.Header, budget_bytes: usize) DecodeError!?[]value.Pixel {
    memory.begin(allocator, budget_bytes);
    defer memory.end();
    return scanlines.decode(bytes, header.size);
}

test "PNG filters preserve RGB8 and RGBA8 across streaming and fallback" {
    const streams = @import("streams.zig");
    const capture = struct {
        fn checkFilters(comptime color: png_format.Color, filters: []const u8) !void {
            const channels = comptime color.samples();
            const allocator = std.testing.allocator;
            const width = 7;
            const row_bytes = width * channels;
            const size: value.Size = .{ .width = width, .height = filters.len };
            var pixels: [3 * width]value.Pixel = undefined;
            for (pixels[0 .. width * filters.len], 0..) |*pixel, i| {
                pixel.* = .{ @intCast(7 + 11 * i), @intCast(101 - 3 * i), @intCast(2 + i * 7), if (channels == 3) 255 else @intCast(254 - 5 * i) };
            }
            var raw: [3 * row_bytes]u8 = undefined;
            for (pixels[0 .. width * filters.len], 0..) |pixel, i| @memcpy(raw[i * channels ..][0..channels], pixel[0..channels]);
            const filtered_row_bytes = comptime png_format.filteredRowBytes(width, color);
            var filtered: [3 * filtered_row_bytes]u8 = undefined;
            streams.filterRows(color, width, filters, &raw, &filtered);

            var output: Writer.Allocating = .init(allocator);
            defer output.deinit();
            try streams.writePng(allocator, &output.writer, size, color, filtered[0 .. filters.len * filtered_row_bytes]);
            const header = try stb.probe(output.written());
            for (filters) |filter_byte| if (filter_byte >= filter_count) {
                try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, output.written(), header, value.max_decode_bytes));
                try std.testing.expectError(error.InvalidImage, decode(allocator, output.written(), header, value.max_decode_bytes));
                return;
            };
            const found = try decode(allocator, output.written(), header, value.max_decode_bytes);
            defer memory.freeBlock(@constCast(found.ptr));
            const legacy = try stb.loadLegacy(allocator, output.written(), header, value.max_decode_bytes);
            defer memory.freeBlock(@constCast(legacy.ptr));
            try std.testing.expectEqualSlices(value.Pixel, pixels[0 .. width * filters.len], legacy);
            try std.testing.expectEqualSlices(value.Pixel, legacy, found);
        }
    };
    for ([_][]const u8{ &.{ 3, 3, 0 }, &.{ 1, 2, 4 }, &.{ 4, 1, 2 }, &.{ 3, 0, 5 } }) |filters| {
        try capture.checkFilters(.rgb, filters);
        try capture.checkFilters(.rgba, filters);
    }
}

test "RGB8 accepts every legal IDAT split and refuses a truncated DEFLATE body" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    var encoded = try streams.singleRgbPng(allocator);
    defer encoded.deinit();
    const payload = streams.firstIdat(encoded.written()[png_format.header_end..]);

    var rebuilt: Writer.Allocating = .init(allocator);
    defer rebuilt.deinit();
    for (0..payload.len + 1) |at| {
        rebuilt.clearRetainingCapacity();
        try streams.splitIdat(&rebuilt.writer, encoded.written()[0..png_format.header_end], payload, at);
        const found = try decode(allocator, rebuilt.written(), streams.single_rgb_header, value.max_decode_bytes);
        defer memory.freeBlock(@constCast(found.ptr));
        try std.testing.expectEqual(streams.single_rgb_pixel, found[0]);
    }
    rebuilt.clearRetainingCapacity();
    try streams.splitIdat(&rebuilt.writer, encoded.written()[0..png_format.header_end], payload[0..3], 1);
    try std.testing.expectError(error.InvalidImage, decode(allocator, rebuilt.written(), streams.single_rgb_header, value.max_decode_bytes));
    try std.testing.expectError(error.ImageTooLarge, decode(allocator, encoded.written(), streams.single_rgb_header, @sizeOf(value.Pixel)));
}

test "RGBA8 rows that straddle the in-place inflate steps reconstruct the source" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    // A row length that divides no step, over more than two steps.
    const size: value.Size = .{ .width = 1000, .height = 160 };
    const row_bytes = size.width * comptime Profile.rgba.samples();
    const filtered_row_bytes = comptime png_format.filteredRowBytes(size.width, .rgba);
    comptime std.debug.assert(scanlines.in_place_step % filtered_row_bytes != 0);
    comptime std.debug.assert(size.height * filtered_row_bytes > 2 * scanlines.in_place_step);
    const raw = try allocator.alloc(u8, size.height * row_bytes);
    defer allocator.free(raw);
    const filtered = try allocator.alloc(u8, size.height * filtered_row_bytes);
    defer allocator.free(filtered);
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    // Few distinct values keep the stream compressible, as screenshots are.
    for (raw) |*byte| byte.* = 16 * random.uintLessThan(u8, 4);
    var filters: [size.height]u8 = undefined;
    for (&filters, 0..) |*filter, y| filter.* = @intCast(y % filter_count);
    streams.filterRows(.rgba, size.width, &filters, raw, filtered);
    var encoded: Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try streams.writePng(allocator, &encoded.writer, size, .rgba, filtered);
    const header = try stb.probe(encoded.written());
    const streamed = (try loadStreaming(allocator, encoded.written(), header, value.max_decode_bytes)) orelse return error.TestUnexpectedResult;
    defer memory.freeBlock(@constCast(streamed.ptr));
    try std.testing.expectEqualSlices(u8, raw, std.mem.sliceAsBytes(streamed));
}

test "RGBA8 accepts every legal IDAT split and refuses short, long and corrupt streams" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    const size: value.Size = .{ .width = 3, .height = 2 };
    const row_bytes = comptime png_format.filteredRowBytes(size.width, .rgba);
    var filtered: [size.height * row_bytes + 1]u8 = undefined;
    for (&filtered, 0..) |*byte, i| byte.* = if (i % row_bytes == 0) @backingInt(png_format.Filter.paeth) else @intCast(i * 29 % 256);
    const exact = filtered[0 .. size.height * row_bytes];
    const header: stb.Header = .{ .size = size, .sample_bytes = 1 };

    var encoded: Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try streams.writePng(allocator, &encoded.writer, size, .rgba, exact);
    const expected = try stb.loadLegacy(allocator, encoded.written(), header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(expected.ptr));
    const payload = streams.firstIdat(encoded.written()[png_format.header_end..]);
    var rebuilt: Writer.Allocating = .init(allocator);
    defer rebuilt.deinit();
    for (0..payload.len + 1) |at| {
        rebuilt.clearRetainingCapacity();
        try streams.splitIdat(&rebuilt.writer, encoded.written()[0..png_format.header_end], payload, at);
        const found = try decode(allocator, rebuilt.written(), header, value.max_decode_bytes);
        defer memory.freeBlock(@constCast(found.ptr));
        try std.testing.expectEqualSlices(value.Pixel, expected, found);
        // A split inside the zlib header or checksum is left to stb.
        if (at < zlib.stream_header_bytes or at > payload.len - zlib.adler_bytes) continue;
        const streamed = (try loadStreaming(allocator, rebuilt.written(), header, value.max_decode_bytes)) orelse return error.TestUnexpectedResult;
        defer memory.freeBlock(@constCast(streamed.ptr));
        try std.testing.expectEqualSlices(value.Pixel, expected, streamed);
    }
    // A stream one byte short of the rows, or one byte past them.
    for ([_][]const u8{ exact[0 .. exact.len - 1], &filtered }) |rows| {
        var wrong: Writer.Allocating = .init(allocator);
        defer wrong.deinit();
        try streams.writePng(allocator, &wrong.writer, size, .rgba, rows);
        try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, wrong.written(), header, value.max_decode_bytes));
    }
    // A truncated DEFLATE body, and one whose first block has the reserved type.
    rebuilt.clearRetainingCapacity();
    try streams.splitIdat(&rebuilt.writer, encoded.written()[0..png_format.header_end], payload[0..3], 1);
    try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, rebuilt.written(), header, value.max_decode_bytes));
    try std.testing.expectError(error.InvalidImage, decode(allocator, rebuilt.written(), header, value.max_decode_bytes));
    const corrupt = try allocator.dupe(u8, payload);
    defer allocator.free(corrupt);
    // The block header follows the zlib header: BFINAL, then BTYPE 3.
    corrupt[zlib.stream_header_bytes] |= 0b111;
    rebuilt.clearRetainingCapacity();
    try streams.splitIdat(&rebuilt.writer, encoded.written()[0..png_format.header_end], corrupt, corrupt.len);
    try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, rebuilt.written(), header, value.max_decode_bytes));
    // The filter bytes are charged with the pixels.
    try std.testing.expectError(error.ImageTooLarge, loadStreaming(allocator, encoded.written(), header, expected.len * @sizeOf(value.Pixel)));
}

test "scanline decoding needs only its own memory and stb keeps its worst-case budget" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    const size: value.Size = .{ .width = 64, .height = 64 };
    const row_bytes = comptime png_format.filteredRowBytes(size.width, .rgb);
    var filtered: [size.height * row_bytes]u8 = undefined;
    for (&filtered, 0..) |*byte, i| byte.* = if (i % row_bytes == 0) @backingInt(png_format.Filter.none) else @intCast(i * 37 % 256);
    var encoded: Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try streams.writePng(allocator, &encoded.writer, size, .rgb, &filtered);
    const header = try stb.probe(encoded.written());
    // Far below stb's budget, which charges three images and a fixed
    // headroom, and above the scanline path's pixels and scratch.
    const budget_bytes = 512 * 1024;
    const pixels = try decode(allocator, encoded.written(), header, budget_bytes);
    defer memory.freeBlock(@constCast(pixels.ptr));
    try std.testing.expectEqual(value.Pixel{ filtered[1], filtered[2], filtered[3], 255 }, pixels[0]);
    try std.testing.expectError(error.ImageTooLarge, stb.loadLegacy(allocator, encoded.written(), header, budget_bytes));
}

test "RGB8 preserves legacy checksum tolerance" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    var encoded = try streams.singleRgbPng(allocator);
    defer encoded.deinit();
    const idat = png_format.header_end;
    const len = streams.firstIdat(encoded.written()[png_format.header_end..]).len;
    const changed = try allocator.dupe(u8, encoded.written());
    defer allocator.free(changed);
    // Alter both the zlib checksum payload and the following PNG CRC.
    changed[idat + png_format.chunk_prefix + len - 1] ^= 1;
    changed[idat + png_format.chunk_prefix + len] ^= 1;
    const found = try decode(allocator, changed, streams.single_rgb_header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(found.ptr));
    try std.testing.expectEqual(streams.single_rgb_pixel, found[0]);
}

test "RGB8 transparent color keys use the legacy decoder" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    const raw = [_]u8{ 0, 23, 57, 91 };
    var png: Writer.Allocating = .init(allocator);
    defer png.deinit();
    try streams.writePng(allocator, &png.writer, .{ .width = 1, .height = 1 }, .rgb, &raw);

    var keyed: Writer.Allocating = .init(allocator);
    defer keyed.deinit();
    try keyed.writer.writeAll(png.written()[0..png_format.header_end]);
    try zlib.chunk(&keyed.writer, png_format.trns_type, &.{ 0, raw[1], 0, raw[2], 0, raw[3] });
    try keyed.writer.writeAll(png.written()[png_format.header_end..]);

    const header = try stb.probe(keyed.written());
    try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, keyed.written(), header, value.max_decode_bytes));
    const pixels = try decode(allocator, keyed.written(), header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(pixels.ptr));
    try std.testing.expectEqual(value.Pixel{ raw[1], raw[2], raw[3], 0 }, pixels[0]);
}

test "Scanline decoding leaves gray-alpha, packed indices, wide samples and interlacing to stb" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    const size: value.Size = .{ .width = 1, .height = 1 };
    const profiles = [_]struct {
        color: png_format.Color,
        depth: u8 = png_format.sample_depth,
        interlace: u8 = 0,
        raw: []const u8,
        palette: ?[]const u8 = null,
        expected: value.Pixel,
    }{
        .{ .color = .gray_alpha, .raw = &.{ 0, 37, 99 }, .expected = .{ 37, 37, 37, 99 } },
        .{ .color = .indexed, .depth = 1, .raw = &.{ 0, 0 }, .palette = &.{ 11, 22, 33 }, .expected = .{ 11, 22, 33, 255 } },
        .{ .color = .rgb, .depth = 16, .raw = &.{ 0, 11, 0, 22, 0, 33, 0 }, .expected = .{ 11, 22, 33, 255 } },
        .{ .color = .rgba, .interlace = 1, .raw = &.{ 0, 11, 22, 33, 44 }, .expected = .{ 11, 22, 33, 44 } },
    };
    for (profiles) |profile| {
        var encoded: Writer.Allocating = .init(allocator);
        defer encoded.deinit();
        try streams.writePng(allocator, &encoded.writer, size, profile.color, profile.raw);

        var header = encoded.written()[0..png_format.header_end].*;
        var fields = png_format.Ihdr.read(&header).?;
        fields.depth = profile.depth;
        fields.interlace_method = profile.interlace;
        header[png_format.dimensions_offset..png_format.header_bytes].* = fields.data();
        png_format.rewriteHeaderCrc(&header);
        try std.testing.expectEqual(@as(?Profile, null), scanlines.streamingProfile(png_format.Ihdr.read(&header).?));

        var patched: Writer.Allocating = .init(allocator);
        defer patched.deinit();
        try patched.writer.writeAll(&header);
        if (profile.palette) |palette| try zlib.chunk(&patched.writer, png_format.plte_type, palette);
        try patched.writer.writeAll(encoded.written()[png_format.header_end..]);

        const metadata = try stb.probe(patched.written());
        try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, patched.written(), metadata, value.max_decode_bytes));
        const pixels = try decode(allocator, patched.written(), metadata, value.max_decode_bytes);
        defer memory.freeBlock(@constCast(pixels.ptr));
        try std.testing.expectEqual(profile.expected, pixels[0]);
    }
}

test "Gray8 and indexed PNG reconstruct every filter across split IDATs" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    // Place every filter both at the top edge and below a previous row.
    const height = 7;
    const max_width = 259;
    var samples: [height * max_width]u8 = undefined;
    var filtered: [height * png_format.filteredRowBytes(max_width, .gray)]u8 = undefined;
    var colors: [png_format.max_palette_entries * png_format.palette_entry_bytes]u8 = undefined;
    var alphas: [png_format.max_palette_entries]u8 = undefined;
    var rows: Writer.Allocating = .init(allocator);
    defer rows.deinit();
    var png: Writer.Allocating = .init(allocator);
    defer png.deinit();
    var split: Writer.Allocating = .init(allocator);
    defer split.deinit();
    for ([_]Profile{ .gray, .indexed }) |profile| {
        for ([_]usize{ 1, 17, 67, max_width }, [_]usize{ 19, 1, 255, 256 }) |width, palette_len| {
            const size: value.Size = .{ .width = width, .height = height };
            const used = samples[0 .. width * height];
            random.bytes(&colors);
            random.bytes(&alphas);
            if (profile == .indexed) {
                for (used) |*sample| sample.* = @intCast(random.uintLessThan(u16, @intCast(palette_len)));
            } else {
                random.bytes(used);
            }
            for (0..filter_count) |first| {
                var filters: [height]u8 = undefined;
                for (&filters, 0..) |*filter, y| filter.* = @intCast((first + y) % filter_count);
                streams.filterRows(profile.color(), width, &filters, used, &filtered);
                rows.clearRetainingCapacity();
                try streams.writeData(allocator, &rows.writer, filtered[0 .. height * png_format.filteredRowBytes(width, profile.color())]);
                const payload = streams.firstIdat(rows.written());

                png.clearRetainingCapacity();
                try streams.writeHeader(&png.writer, size, profile.color());
                if (profile == .indexed) {
                    try zlib.chunk(&png.writer, png_format.plte_type, colors[0 .. palette_len * png_format.palette_entry_bytes]);
                    if (first % 2 == 0) try zlib.chunk(&png.writer, png_format.trns_type, alphas[0..palette_len]);
                    if (first == 1) try zlib.chunk(&png.writer, png_format.trns_type, alphas[0..@divFloor(palette_len, 2)]);
                }
                split.clearRetainingCapacity();
                try streams.splitIdat(&split.writer, png.written(), payload, @divFloor(payload.len, 2));
                const bytes = split.written();
                const header = try stb.probe(bytes);
                const streamed = (try loadStreaming(allocator, bytes, header, value.max_decode_bytes)) orelse return error.TestUnexpectedResult;
                defer memory.freeBlock(@constCast(streamed.ptr));
                const legacy = try stb.loadLegacy(allocator, bytes, header, value.max_decode_bytes);
                defer memory.freeBlock(@constCast(legacy.ptr));
                try std.testing.expectEqualSlices(value.Pixel, legacy, streamed);
            }
        }
    }
}

test "Gray8 color keys and invalid palette indices preserve fallback behavior" {
    const streams = @import("streams.zig");
    const allocator = std.testing.allocator;
    const size: value.Size = .{ .width = 1, .height = 1 };
    const cases = [_]struct { profile: Profile, palette: []const u8, alpha: []const u8, sample: u8 }{
        .{ .profile = .gray, .palette = "", .alpha = &.{ 0, 37 }, .sample = 37 },
        .{ .profile = .indexed, .palette = &.{ 11, 22, 33 }, .alpha = &.{127}, .sample = 255 },
        .{ .profile = .indexed, .palette = &.{ 11, 22, 33 }, .alpha = &.{ 127, 255 }, .sample = 0 },
    };
    for (cases, 0..) |case, i| {
        var png: Writer.Allocating = .init(allocator);
        defer png.deinit();
        try streams.writeHeader(&png.writer, size, case.profile.color());
        if (case.palette.len != 0) try zlib.chunk(&png.writer, png_format.plte_type, case.palette);
        try zlib.chunk(&png.writer, png_format.trns_type, case.alpha);
        try streams.writeData(allocator, &png.writer, &.{ 0, case.sample });
        const header = try stb.probe(png.written());
        try std.testing.expectEqual(@as(?[]value.Pixel, null), try loadStreaming(allocator, png.written(), header, value.max_decode_bytes));
        if (i == cases.len - 1) {
            try std.testing.expectError(error.InvalidImage, stb.loadLegacy(allocator, png.written(), header, value.max_decode_bytes));
            try std.testing.expectError(error.InvalidImage, decode(allocator, png.written(), header, value.max_decode_bytes));
            continue;
        }
        const legacy = try stb.loadLegacy(allocator, png.written(), header, value.max_decode_bytes);
        defer memory.freeBlock(@constCast(legacy.ptr));
        const decoded = try decode(allocator, png.written(), header, value.max_decode_bytes);
        defer memory.freeBlock(@constCast(decoded.ptr));
        try std.testing.expectEqual(legacy.len, decoded.len);
        // stb leaves out-of-range palette entries undefined.
        if (case.profile == .gray) try std.testing.expectEqualSlices(value.Pixel, legacy, decoded);
    }
}

test "the streaming probe agrees with the PNG header layout" {
    const read = struct {
        fn profile(bytes: []const u8) ?Profile {
            return scanlines.streamingProfile(png_format.Ihdr.read(bytes) orelse return null);
        }
        fn header(fields: png_format.Ihdr) [png_format.header_bytes]u8 {
            return png_format.header_prefix.* ++ fields.data();
        }
        fn fieldsProfile(fields: png_format.Ihdr) ?Profile {
            const bytes = header(fields);
            return profile(&bytes);
        }
    };
    const rgba: png_format.Ihdr = .{
        .width = 253,
        .height = 58,
        .depth = png_format.sample_depth,
        .color = @backingInt(png_format.Color.rgba),
        .compression_method = 0,
        .filter_method = 0,
        .interlace_method = 0,
    };
    var header = read.header(rgba);
    try std.testing.expectEqual(@as(?Profile, .rgba), read.profile(&header));
    try std.testing.expectEqual(@as(?Profile, null), read.profile(header[0 .. header.len - 1]));
    var fields = rgba;
    fields.color = @backingInt(png_format.Color.rgb);
    try std.testing.expectEqual(@as(?Profile, .rgb), read.fieldsProfile(fields));
    fields.depth = 16;
    try std.testing.expectEqual(@as(?Profile, null), read.fieldsProfile(fields));
    fields = rgba;
    fields.interlace_method = 1;
    try std.testing.expectEqual(@as(?Profile, null), read.fieldsProfile(fields));
    for ([_]Profile{ .indexed, .gray }) |kind| {
        fields = rgba;
        fields.color = @backingInt(kind);
        try std.testing.expectEqual(@as(?Profile, kind), read.fieldsProfile(fields));
    }
    for (0..png_format.header_prefix.len) |i| {
        header[i] ^= 1;
        try std.testing.expectEqual(@as(?Profile, null), read.profile(&header));
        header[i] ^= 1;
    }
}

test "fuzz streaming PNG reconstruction" {
    const streams = @import("streams.zig");
    const fuzz_profiles = std.enums.values(Profile);
    const fuzz_filter_count: u8 = filter_count + 1; // Every filter and the first invalid byte.
    const fuzz_split_seed = fuzz_profiles.len * fuzz_filter_count;
    const capture = struct {
        fn fuzzStreamingRows(_: void, smith: *std.testing.Smith) !void {
            const allocator = std.testing.allocator;
            const profile_count: u8 = fuzz_profiles.len;
            const seed = smith.valueRangeAtMost(u8, 0, 2 * fuzz_split_seed - 1);
            const profile = fuzz_profiles[seed % profile_count];
            const max_width = 24;
            const max_height = 8;
            const width = smith.valueRangeAtMost(u8, 1, max_width);
            const height = smith.valueRangeAtMost(u8, 1, max_height);
            const size: value.Size = .{ .width = width, .height = height };
            var rows: [max_height * png_format.filteredRowBytes(max_width, .rgba)]u8 = undefined;
            const row_bytes = png_format.filteredRowBytes(size.width, profile.color());
            const valid = rows[0 .. size.height * row_bytes];
            const length = if (smith.value(bool)) smith.slice(valid) else complete: {
                for (0..size.height) |y| {
                    const row = valid[y * row_bytes ..][0..row_bytes];
                    row[0] = if (y == 0) @divFloor(seed, profile_count) % fuzz_filter_count else smith.valueRangeAtMost(u8, 0, fuzz_filter_count - 1);
                    for (row[1..]) |*sample| sample.* = smith.value(u8);
                }
                break :complete valid.len;
            };
            var output: Writer.Allocating = .init(allocator);
            defer output.deinit();
            try streams.writeHeader(&output.writer, size, profile.color());
            switch (profile) {
                .indexed => {
                    // Every reconstructed byte must name a defined palette entry.
                    var colors: [png_format.max_palette_entries * png_format.palette_entry_bytes]u8 = undefined;
                    var alphas: [png_format.max_palette_entries]u8 = undefined;
                    for (&colors) |*sample| sample.* = smith.value(u8);
                    const alpha_count = smith.valueRangeAtMost(u16, 1, alphas.len);
                    for (alphas[0..alpha_count]) |*sample| sample.* = smith.value(u8);
                    try zlib.chunk(&output.writer, png_format.plte_type, &colors);
                    try zlib.chunk(&output.writer, png_format.trns_type, alphas[0..alpha_count]);
                },
                .gray => if (smith.value(bool)) try zlib.chunk(&output.writer, png_format.trns_type, &.{ 0, smith.value(u8) }),
                .rgb, .rgba => {},
            }
            const idat_offset = output.written().len;
            try streams.writeData(allocator, &output.writer, valid[0..length]);
            var split: Writer.Allocating = .init(allocator);
            defer split.deinit();
            const bytes = if (seed >= fuzz_split_seed) split_bytes: {
                const payload = streams.firstIdat(output.written()[idat_offset..]);
                const offset = smith.valueRangeAtMost(u16, 0, @intCast(payload.len));
                try streams.splitIdat(&split.writer, output.written()[0..idat_offset], payload, offset);
                break :split_bytes split.written();
            } else output.written();
            const header: stb.Header = .{ .size = size, .sample_bytes = 1 };
            const found = try loadStreaming(allocator, bytes, header, value.max_decode_bytes) orelse return;
            defer memory.freeBlock(@constCast(found.ptr));
            const legacy = try stb.loadLegacy(allocator, bytes, header, value.max_decode_bytes);
            defer memory.freeBlock(@constCast(legacy.ptr));
            try std.testing.expectEqualSlices(value.Pixel, legacy, found);
        }
    };
    comptime var corpus: []const []const u8 = &.{};
    inline for (0..2 * fuzz_split_seed) |seed| corpus = corpus ++ .{&[_]u8{seed}};
    try std.testing.fuzz({}, capture.fuzzStreamingRows, .{ .corpus = corpus });
}

test {
    std.testing.refAllDecls(@This());
}
