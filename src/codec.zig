//! Detects, reads and decodes bounded PNG, JPEG, or WebP inputs, and encodes PNG.
const std = @import("std");
const value = @import("value.zig");
const webp = @import("codec/webp.zig");
const jpeg = @import("codec/jpeg.zig");
const png = @import("codec/png.zig");
const memory = @import("codec_memory");
const Allocator = std.mem.Allocator;
const Image = value.Image;
const Pixel = value.Pixel;
const Size = value.Size;
const Io = std.Io;

/// Encodes a valid image as PNG.
pub const encodePng = png.encode;
/// Encodes PNG rows, with optional I/O concurrency for compression.
pub const encodePngRows = png.encodeRows;
/// Allocation, invalid image or output failures while encoding.
pub const EncodeError = png.EncodeError;
/// The largest encoded input file or byte stream accepted, in bytes.
pub const max_encoded_bytes = value.max_encoded_bytes;

/// The encoded format identified by the decoder. It is non-exhaustive
/// because a release may add a format: a switch over it needs a `_` or
/// `else` prong.
pub const Format = format: {
    const names = std.meta.fieldNames(@TypeOf(formats));
    break :format @Enum(u8, .nonexhaustive, names, &std.simd.iota(u8, names.len));
};

// The memory module exports the allocation hooks the C codecs call, so it is
// analyzed in every build that links the decoders, decoding or not.
comptime {
    _ = memory;
    for (@typeInfo(@TypeOf(formats)).@"struct".field_names) |name| {
        const format = @field(formats, name);
        for (.{ "matches", "probe", "decode", "DecodeError" }) |decl| {
            if (!@hasDecl(format, decl)) @compileError(name ++ " codec must declare " ++ decl);
        }
    }
}

/// An image with decoder-owned pixels, released by deinit.
pub const Decoded = struct {
    /// View of the decoded RGBA8 pixels, valid until deinit.
    image: Image,
    /// Format identified in the encoded input.
    format: Format,

    /// Releases the pixels. Every decoder returns a codec memory block,
    /// which records the allocator that owns it.
    pub fn deinit(self: *Decoded) void {
        // The const view still owns the mutable decoder allocation.
        memory.freeBlock(@constCast(self.image.pixels.ptr));
        self.* = undefined;
    }
};

/// Malformed, unsupported, or over-limit image inputs.
pub const DecodeError = errors: {
    var result: type = error{UnsupportedImageFormat};
    for (@typeInfo(@TypeOf(formats)).@"struct".field_names) |name| {
        result = result || @field(formats, name).DecodeError;
    }
    break :errors result;
};

/// Failures opening or reading an input file.
pub const ReadError = Io.File.OpenError || Io.File.LengthError || Io.File.ReadPositionalError ||
    Allocator.Error || error{ ImageTooLarge, InputChanged };

/// An opened encoded input. The opener owns the handle and closes it.
pub const FileInput = struct {
    file: Io.File,
    length: usize,

    /// Opens a non-directory file and validates its encoded size.
    pub fn open(io: Io, path: []const u8) ReadError!FileInput {
        const file = try Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
        errdefer file.close(io);
        return .{ .file = file, .length = try encodedLength(io, file) };
    }

    /// Releases the opened handle after all readers finish.
    pub fn close(self: FileInput, io: Io) void {
        self.file.close(io);
    }

    /// Reads the dimensions from this handle without decoding pixels.
    pub fn probe(self: FileInput, io: Io, allocator: Allocator, budget_bytes: usize) (ReadError || DecodeError)!Size {
        var prefix: [probe_prefix_bytes]u8 = undefined;
        const header = prefix[0..@min(self.length, prefix.len)];
        try readBytes(io, self.file, header);
        if (probeSize(header, budget_bytes)) |size| {
            return size;
        } else |err| {
            // JPEG metadata and WebP chunks can put dimensions past the prefix.
            if (err != error.InvalidImage or header.len == self.length) return err;
        }
        const bytes = try readEncoded(io, allocator, self.file, self.length);
        defer value.freeUnfilled(u8, allocator, bytes);
        return probeSize(bytes, budget_bytes);
    }

    /// Decodes any supported profile from this handle. The caller owns the pixels.
    pub fn decode(self: FileInput, io: Io, allocator: Allocator, budget_bytes: usize) (ReadError || DecodeError)!Decoded {
        const bytes = try readEncoded(io, allocator, self.file, self.length);
        defer value.freeUnfilled(u8, allocator, bytes);
        return codec.decode(allocator, bytes, budget_bytes);
    }
};

const formats = .{ .png = png, .jpeg = jpeg, .webp = webp };
// FileInput.decode shadows the file-level decode inside FileInput.
const codec = @This();

const probe_prefix_bytes = 4096;

/// Checks the encoded size, image dimensions and decode budget before
/// allocating pixels. budget_bytes is the decode memory budget in bytes, clamped to
/// max_decode_bytes. The caller owns the result.
pub fn decode(allocator: Allocator, bytes: []const u8, budget_bytes: usize) DecodeError!Decoded {
    if (bytes.len > max_encoded_bytes) return error.ImageTooLarge;
    switch (try detect(bytes)) {
        inline else => |tag| {
            const format = @field(formats, @tagName(tag));
            const probed = try probeFormat(format.probe, bytes, budget_bytes);
            const pixels = try format.decode(allocator, bytes, probed.header, probed.budget_bytes);
            return owned(probed.header.size, pixels, tag);
        },
        // detect returns only named formats.
        _ => return error.UnsupportedImageFormat,
    }
}

/// Reads a file of at most max_encoded_bytes and decodes it within budget_bytes, the
/// decode memory budget in bytes, clamped to max_decode_bytes. The caller
/// owns the result.
pub fn decodeFile(io: Io, allocator: Allocator, path: []const u8, budget_bytes: usize) (ReadError || DecodeError)!Decoded {
    const input = try FileInput.open(io, path);
    defer input.close(io);
    return input.decode(io, allocator, budget_bytes);
}

/// Reads a file of at most max_encoded_bytes. The caller owns the returned bytes.
pub fn readFile(io: Io, allocator: Allocator, path: []const u8) ReadError![]u8 {
    const input = try FileInput.open(io, path);
    defer input.close(io);
    return readEncoded(io, allocator, input.file, input.length);
}

fn Probed(comptime probe: anytype) type {
    const Header = @typeInfo(@typeInfo(@TypeOf(probe)).@"fn".return_type.?).error_union.payload;
    return struct { header: Header, budget_bytes: usize };
}

fn probeSize(bytes: []const u8, budget_bytes: usize) DecodeError!Size {
    switch (try detect(bytes)) {
        inline else => |tag| return (try probeFormat(@field(formats, @tagName(tag)).probe, bytes, budget_bytes)).header.size,
        // detect returns only named formats.
        _ => return error.UnsupportedImageFormat,
    }
}

fn detect(bytes: []const u8) DecodeError!Format {
    inline for (@typeInfo(@TypeOf(formats)).@"struct".field_names) |name| {
        if (@field(formats, name).matches(bytes)) return @field(Format, name);
    }
    return error.UnsupportedImageFormat;
}

// Out of line because inlining it into each format measured larger on the
// Linux musl CLIs with Zig 0.17.1; see PR #90.
noinline fn probeFormat(comptime probe: anytype, bytes: []const u8, budget_bytes: usize) DecodeError!Probed(probe) {
    const clamped_bytes = @min(budget_bytes, value.max_decode_bytes);
    const header = try probe(bytes);
    // The decoded pixels are the one allocation every format makes, so this
    // is where every format refuses an image past the budget.
    if (try pixelCount(header.size) > @divFloor(clamped_bytes, @sizeOf(Pixel))) return error.ImageTooLarge;
    return .{ .header = header, .budget_bytes = clamped_bytes };
}

fn owned(size: Size, pixels: []const Pixel, format: Format) Decoded {
    return .{
        .image = .{ .width = size.width, .height = size.height, .pixels = pixels },
        .format = format,
    };
}

fn encodedLength(io: Io, file: Io.File) ReadError!usize {
    const length = try file.length(io);
    if (length > max_encoded_bytes) return error.ImageTooLarge;
    return @intCast(length);
}

fn readEncoded(io: Io, allocator: Allocator, file: Io.File, length: usize) ReadError![]u8 {
    // A successful positional read initializes the entire buffer before it escapes.
    const bytes = try value.allocUnfilled(u8, allocator, length);
    errdefer value.freeUnfilled(u8, allocator, bytes);
    try readBytes(io, file, bytes);
    return bytes;
}

fn readBytes(io: Io, file: Io.File, bytes: []u8) ReadError!void {
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InputChanged;
}

fn pixelCount(size: Size) DecodeError!usize {
    return size.pixelCount() orelse if (size.width == 0 or size.height == 0) error.InvalidImage else error.ImageTooLarge;
}

test "invalid PNG input fails instead of looking unchanged" {
    try std.testing.expectError(error.UnsupportedImageFormat, decode(std.testing.allocator, "not a PNG", value.max_decode_bytes));
    try std.testing.expectError(error.InvalidImage, decode(std.testing.allocator, "\x89PNG\r\n\x1a\n", value.max_decode_bytes));
}

test "an encoded PNG decodes to the same pixels" {
    const pixels = [_]Pixel{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 128 }, .{ 7, 8, 9, 0 }, .{ 250, 251, 252, 253 } };
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try encodePng(std.testing.allocator, .{ .width = 2, .height = 2, .pixels = &pixels }, &out.writer);
    var decoded = try decode(std.testing.allocator, out.written(), value.max_decode_bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(Pixel, &pixels, decoded.image.pixels);
}

test "incompressible PNG rows round trip without expansion beyond stored blocks" {
    const width = 137;
    const height = 89;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, width * height);
    defer allocator.free(pixels);
    var random = std.Random.DefaultPrng.init(std.testing.random_seed);
    random.random().bytes(std.mem.sliceAsBytes(pixels));
    var output: Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try encodePng(allocator, .{ .width = width, .height = height, .pixels = pixels }, &output.writer);
    const raw_bytes = width * height * @sizeOf(Pixel);
    try std.testing.expect(output.written().len <= raw_bytes + height + 128);
    var decoded = try decode(allocator, output.written(), value.max_decode_bytes);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(Pixel, pixels, decoded.image.pixels);
}

test "every format refuses pixels past the decode budget when probing" {
    const allocator = std.testing.allocator;
    const pixels = [_]Pixel{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    var png_bytes: Io.Writer.Allocating = .init(allocator);
    defer png_bytes.deinit();
    try encodePng(allocator, .{ .width = 2, .height = 1, .pixels = &pixels }, &png_bytes.writer);
    const jpeg_frame = @import("testing/jpeg.zig").header(.baseline, 2, 1);
    // A lossless WebP header: signature 0x2f, then width - 1 and height - 1.
    const webp_header = webp.riff ++ "\x12\x00\x00\x00" ++ webp.webp ++ "VP8L\x05\x00\x00\x00\x2f\x01\x00\x00\x00\x00";
    const budget = pixels.len * @sizeOf(Pixel);
    for ([_][]const u8{ png_bytes.written(), &jpeg_frame, webp_header }) |bytes| {
        try std.testing.expectEqual(Size{ .width = 2, .height = 1 }, try probeSize(bytes, budget));
        try std.testing.expectError(error.ImageTooLarge, probeSize(bytes, budget - 1));
    }
}

test "header preflight handles JPEG metadata beyond its initial read" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const metadata_len = probe_prefix_bytes + 128;
    const frame = @import("testing/jpeg.zig").startOfFrame(.baseline, 2, 1);
    const app1 = @import("testing/jpeg.zig").soi ++ "\xff\xe1".*;
    var bytes: [app1.len + @sizeOf(u16) + metadata_len + frame.len]u8 = @splat(0);
    bytes[0..app1.len].* = app1;
    std.mem.writeInt(u16, bytes[app1.len..][0..@sizeOf(u16)], metadata_len + @sizeOf(u16), .big);
    bytes[app1.len + @sizeOf(u16) + metadata_len ..][0..frame.len].* = frame;
    try tmp.dir.writeFile(io, .{ .sub_path = "header.jpg", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "header.jpg", allocator);
    defer allocator.free(path);
    const input = try FileInput.open(io, path);
    defer input.close(io);
    try std.testing.expectEqual(Size{ .width = 2, .height = 1 }, try input.probe(io, allocator, value.max_decode_bytes));
}

test "reading a file releases each allocation on failure" {
    const Check = struct {
        fn readOnce(allocator: Allocator, dir: Io.Dir, name: []const u8) !void {
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const length = try dir.realPathFile(std.testing.io, name, &path_buffer);
            allocator.free(try readFile(std.testing.io, allocator, path_buffer[0..length]));
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.png", .data = "\x89PNG\r\n\x1a\n" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.readOnce, .{ tmp.dir, "input.png" });
}

test {
    std.testing.refAllDecls(jpeg);
    std.testing.refAllDecls(webp);
    std.testing.refAllDecls(png);
    std.testing.refAllDecls(memory);
}

test {
    std.testing.refAllDecls(@This());
}
