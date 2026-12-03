//! Encodes borrowed or staged pixel rows as PNG.

const std = @import("std");
const zlib = @import("zlib.zig");
const value = @import("../../value.zig");
const png_format = @import("png_format");
const simd = @import("simd.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const Image = value.Image;

/// A parallel encode failed, and a compression worker it waited for before
/// freeing their buffers failed too. Neither failure's own error is kept.
pub const TwoFailures = error{EncodeFailedTwice};

/// Allocation, invalid image or output failures while encoding, or two of them.
pub const EncodeError = zlib.CompressError || Image.Invalid || TwoFailures;

/// The row source encodeRows reads for encode: rows borrowed from an image.
const BorrowedRows = struct {
    image: Image,

    /// Rows stay readable for the whole encode, so none is copied.
    pub const staged = false;

    /// Whether every pixel of the image has alpha 255.
    pub fn isOpaque(self: BorrowedRows) bool {
        return self.image.isOpaque();
    }

    /// Row y of the image; scratch is unused.
    pub fn row(self: BorrowedRows, y: usize, _: []value.Pixel) []const value.Pixel {
        return self.image.row(y);
    }
};

/// A strip a worker compresses while the encoder fills the next one.
const StripTask = Io.Future(zlib.CompressError!zlib.Strip.Result);

const strip_rows = 8;

const parallel_min_bytes = 6 * 1024 * 1024;

// A smaller strip cuts the worker buffers while still amortizing deflate
// setup and dictionary hand-off across enough rows.
const target_strip_bytes = 256 * 1024;

const max_strip_workers = 4;

const filter_sample_pixels = 6;

const filter_switch_margin = 4;

const rgb_samples = png_format.Color.rgb.samples();

const channels = @sizeOf(value.Pixel);

/// Encodes a valid image. Allocates the compressor and its row buffers.
pub fn encode(allocator: Allocator, image: Image, output: *Writer) EncodeError!void {
    if (!image.valid()) return error.InvalidImage;
    return encodeRows(null, allocator, image.size(), BorrowedRows{ .image = image }, output);
}

/// Encodes PNG rows, optionally using parallel compression. A row source
/// supplies row(y, scratch) returning size.width pixels and isOpaque()
/// reporting whether all pixels have alpha 255. Its comptime staged bool
/// selects serial buffering. A staged source can return scratch or a row
/// to copy immediately. A borrowed source receives empty scratch in serial
/// mode and keeps each row readable through the next source call.
pub fn encodeRows(io: ?Io, allocator: Allocator, size: value.Size, source: anytype, output: *Writer) EncodeError!void {
    const Source = @TypeOf(source);
    if (!@hasDecl(Source, "row"))
        @compileError("a PNG row source must provide row(y, scratch) returning []const Pixel");
    if (!@hasDecl(Source, "isOpaque"))
        @compileError("a PNG row source must provide isOpaque() returning bool");
    if (!@hasDecl(Source, "staged") or @TypeOf(Source.staged) != bool)
        @compileError("a PNG row source must declare staged as a comptime bool");
    if (size.pixelCount() == null) return error.InvalidImage;
    const color: png_format.Color = if (source.isOpaque()) .rgb else .rgba;
    // Valid images have at most max_extent pixels per axis, which fits u32.
    try png_format.writeHeader(zlib.chunk, output, @intCast(size.width), @intCast(size.height), color);

    const encoded_row_bytes = encodedRowBytes(size.width, color);
    // The image's size alone picks the encoder, so a sheet's bytes do not
    // depend on the machine or on whether the caller passed an Io.
    if (encoded_row_bytes * size.height >= parallel_min_bytes) {
        // std.Io exposes no CPU count. Without an Io, one worker compresses
        // each strip in turn.
        const workers = if (io != null) @min(max_strip_workers, std.Thread.getCpuCount() catch 1) else 1;
        // One worker gains nothing from handing each strip to a thread.
        try encodeStrips(if (workers > 1) io else null, allocator, size, source, output, color, workers);
    } else {
        try encodeSerial(allocator, size, source, output, color);
    }
    try zlib.chunk(output, png_format.iend_type, "");
}

/// A filtered row's bytes: the filter byte and the row's samples.
fn encodedRowBytes(width: usize, color: png_format.Color) usize {
    return 1 + width * color.samples();
}

fn encodeSerial(allocator: Allocator, size: value.Size, source: anytype, output: *Writer, color: png_format.Color) EncodeError!void {
    const encoded_row_bytes = encodedRowBytes(size.width, color);
    const row_bytes = size.width * channels;
    const staged_rows: usize = if (@TypeOf(source).staged) strip_rows + 1 else 0;
    const buffer_bytes = zlib.chunk_bytes + row_bytes + staged_rows * row_bytes;
    // filterRow writes each filtered row, staging is written row by row before
    // it is read, and zlib reads only output it has written.
    const words = try value.allocUnfilled(u32, allocator, unfilledWords(buffer_bytes));
    defer value.freeUnfilled(u32, allocator, words);
    const buffer = std.mem.sliceAsBytes(words)[0..buffer_bytes];
    const filtered = buffer[zlib.chunk_bytes..][0..row_bytes];
    const staging = std.mem.bytesAsSlice(value.Pixel, buffer[zlib.chunk_bytes + row_bytes ..]);
    var above: []const u8 = &.{};
    var compress: zlib.Deflater = undefined;
    var backing = allocator;
    try compress.init(&backing, output, buffer[0..zlib.chunk_bytes]);
    defer compress.deinit();
    for (0..size.height) |y| {
        const pixels = if (staged_rows == 0) source.row(y, &.{}) else staged: {
            if (y % strip_rows == 0) {
                // One extra slot preserves the previous filtered row while
                // the source supplies the next strip.
                for (y..@min(size.height, y + strip_rows)) |index| {
                    const buffer_row = staging[(index % staged_rows) * size.width ..][0..size.width];
                    const produced = source.row(index, buffer_row);
                    if (produced.ptr != buffer_row.ptr) @memcpy(buffer_row, produced);
                }
            }
            break :staged staging[(y % staged_rows) * size.width ..][0..size.width];
        };
        const row = std.mem.sliceAsBytes(pixels);
        const encoded = filtered[0 .. encoded_row_bytes - 1];
        const method = filterRow(row, above, encoded, filtered, color);
        try compress.write(&.{@backingInt(method)});
        try compress.write(encoded);
        above = row;
    }
    try compress.finish();
}

fn encodeStrips(io: ?Io, allocator: Allocator, size: value.Size, source: anytype, output: *Writer, color: png_format.Color, workers: usize) EncodeError!void {
    const encoded_row_bytes = encodedRowBytes(size.width, color);
    const rows_per_strip = @max(1, @divFloor(target_strip_bytes, encoded_row_bytes));
    const strip_bytes = rows_per_strip * encoded_row_bytes;
    const compressed_bytes = zlib.Strip.outputBound(strip_bytes);
    const slot_bytes = zlib.strip_history_bytes + strip_bytes + compressed_bytes;
    const row_bytes = size.width * channels;
    // Each slot's output area is written only up to its compressed size, so
    // filled storage would touch pages the strip never reads.
    const buffer_bytes = 3 * row_bytes + workers * slot_bytes;
    const words = try value.allocUnfilled(u32, allocator, unfilledWords(buffer_bytes));
    defer value.freeUnfilled(u32, allocator, words);
    const buffer = std.mem.sliceAsBytes(words)[0..buffer_bytes];
    const rows = std.mem.bytesAsSlice(value.Pixel, buffer[0 .. 2 * row_bytes]);
    const paeth_scratch = buffer[2 * row_bytes ..][0..row_bytes];
    const slots = buffer[3 * row_bytes ..];

    var backing = allocator;
    var streams: [max_strip_workers]zlib.Strip = undefined;
    var initialized: usize = 0;
    defer for (streams[0..initialized]) |*stream| stream.deinit();
    for (streams[0..workers]) |*stream| {
        try stream.init(&backing);
        initialized += 1;
    }
    var pending: [max_strip_workers]?StripTask = @splat(null);
    // Every return after a worker starts goes through settle, or through the
    // last collect when nothing failed, so no worker still uses the buffers
    // freed above.
    defer for (pending[0..workers]) |slot| std.debug.assert(slot == null);

    var stream: zlib.StripStream = .{ .output = output };
    try stream.start();
    var previous: []const u8 = &.{};
    var above: []const u8 = &.{};
    var first: usize = 0;
    var index: usize = 0;
    while (first < size.height) : (index += 1) {
        const slot = index % workers;
        collect(io, &pending[slot], &stream) catch |err| return settle(io, pending[0..workers], err);
        const workspace = slots[slot * slot_bytes ..][0..slot_bytes];
        const history = workspace[0..@min(zlib.strip_history_bytes, previous.len)];
        // With several slots, consecutive strips live in different slots, so
        // the previous input stays intact while its worker compresses it.
        // With one slot, that strip is already compressed, and its tail lies
        // past the history region it is copied into.
        @memcpy(history, previous[previous.len - history.len ..]);
        const end = @min(size.height, first + rows_per_strip);
        const input = workspace[zlib.strip_history_bytes..][0 .. (end - first) * encoded_row_bytes];
        for (first..end) |y| {
            const scratch = rows[(y % 2) * size.width ..][0..size.width];
            const produced = source.row(y, scratch);
            // A staged source may return a row it reuses on its next call;
            // the copy keeps it readable as the predictor's row above.
            if (@TypeOf(source).staged and produced.ptr != scratch.ptr) @memcpy(scratch, produced);
            const row = std.mem.sliceAsBytes(if (@TypeOf(source).staged) scratch else produced);
            const encoded_row = input[(y - first) * encoded_row_bytes ..][0..encoded_row_bytes];
            encoded_row[0] = @backingInt(filterRow(row, above, encoded_row[1..], paeth_scratch, color));
            above = row;
        }
        const out = workspace[zlib.strip_history_bytes + strip_bytes ..];
        const flush: zlib.Strip.Flush = if (end == size.height) .finish else .sync;
        if (io) |threads| {
            pending[slot] = threads.async(zlib.Strip.compress, .{ &streams[slot], history, input, out, flush });
        } else {
            try stream.write(try zlib.Strip.compress(&streams[slot], history, input, out, flush));
        }
        previous = input;
        first = end;
    }
    for (index -| workers..index) |i| {
        collect(io, &pending[i % workers], &stream) catch |err| return settle(io, pending[0..workers], err);
    }
    try stream.finish();
}

/// Writes a pending strip's result, emptying its slot first so that a failed
/// worker is counted once.
fn collect(io: ?Io, slot: *?StripTask, stream: *zlib.StripStream) zlib.CompressError!void {
    var task = slot.* orelse return;
    slot.* = null;
    try stream.write(try task.await(io.?));
}

/// Waits for every pending strip, so its buffers can be freed, and returns
/// failure, or error.EncodeFailedTwice when a waited worker failed too.
fn settle(io: ?Io, pending: []?StripTask, failure: EncodeError) EncodeError {
    @branchHint(.cold);
    var failed_too = false;
    for (pending) |*slot| {
        var task = slot.* orelse continue;
        slot.* = null;
        if (task.await(io.?)) |_| {} else |_| failed_too = true;
    }
    return if (failed_too) error.EncodeFailedTwice else failure;
}

fn unfilledWords(bytes: usize) usize {
    // The divisor is a nonzero constant, so the division cannot fail.
    return @divCeil(bytes, @sizeOf(u32));
}

/// Writes row's filtered bytes, 3 or 4 per pixel, into out and returns the
/// filter used. Paeth works in scratch, which holds 4 bytes per pixel and
/// either shares its start with out or does not overlap it.
fn filterRow(row: []const u8, above: []const u8, out: []u8, scratch: []u8, color: png_format.Color) png_format.Filter {
    std.debug.assert(color == .rgb or color == .rgba);
    const rgb_only = color == .rgb;
    if (above.len == 0) {
        if (rgb_only) packRgb(false, out, row, &.{}) else @memcpy(out, row);
        return .up;
    }
    if (rgb_only and std.mem.eql(u8, row, above)) {
        @memset(out, 0);
        return .up;
    }
    const method = if (rgb_only) preferredFilter(row, above) else .up;
    switch (method) {
        .sub => {
            out[0..rgb_samples].* = row[0..rgb_samples].*;
            packRgb(true, out[rgb_samples..], row[channels..], row[0 .. row.len - channels]);
        },
        .paeth => {
            filterPaeth(scratch, row, above);
            packRgb(false, out, scratch, &.{});
        },
        else => if (rgb_only) {
            packRgb(true, out, row, above);
        } else filter(out, row, above),
    }
    return method;
}

fn packRgb(comptime subtract: bool, bytes: []u8, current: []const u8, predictor: []const u8) void {
    const lanes = simd.scanline_bytes;
    const Blocks = @Vector(lanes, u8);
    const indices = [_]i32{ 0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 15, 15, 15, 15 };
    const picks: @Vector(indices.len, i32) = indices;
    comptime std.debug.assert(@typeInfo(@TypeOf(picks)).vector.len == lanes);
    var i: usize = 0;
    var out: usize = 0;
    while (i + lanes <= current.len and out + lanes <= bytes.len) : (i += lanes) {
        // A 12-byte store is split into scalar moves. The whole-vector store
        // stays within bytes, and its four surplus bytes are overwritten by
        // the next block or the scalar tail.
        var block = @as(*align(1) const Blocks, @ptrCast(current[i..][0..lanes])).*;
        if (subtract) block -%= @as(*align(1) const Blocks, @ptrCast(predictor[i..][0..lanes])).*;
        @as(*align(1) Blocks, @ptrCast(bytes[out..][0..lanes])).* = @shuffle(u8, block, undefined, picks);
        out += @divExact(lanes, channels) * rgb_samples;
    }
    while (i < current.len) : (i += channels) {
        const block: @Vector(rgb_samples, u8) = current[i..][0..rgb_samples].*;
        bytes[out..][0..rgb_samples].* = if (subtract) block -% @as(@Vector(rgb_samples, u8), predictor[i..][0..rgb_samples].*) else block;
        out += rgb_samples;
    }
    std.debug.assert(out == bytes.len);
}

fn filter(out: []u8, current: []const u8, predictor: []const u8) void {
    const lanes = simd.byte_lanes;
    const Vector = @Vector(lanes, u8);
    var i: usize = 0;
    while (i + lanes <= out.len) : (i += lanes) {
        const here: Vector = current[i..][0..lanes].*;
        const from: Vector = predictor[i..][0..lanes].*;
        out[i..][0..lanes].* = here -% from;
    }
    for (out[i..], current[i..], predictor[i..]) |*byte, now, from| byte.* = now -% from;
}

fn preferredFilter(row: []const u8, above: []const u8) png_format.Filter {
    // Nonzero residuals interrupt runs. Sample the row and favor Up when
    // choosing another predictor saves only a few of them.
    var up: usize = 0;
    var sub: usize = 0;
    var paeth: usize = 0;
    var x: usize = 2 * channels;
    while (x + channels < row.len) : (x += filter_sample_pixels * channels) {
        const middle = std.mem.readInt(u32, row[x..][0..channels], .little);
        if (middle == std.mem.readInt(u32, row[x - channels ..][0..channels], .little) and
            middle == std.mem.readInt(u32, above[x..][0..channels], .little)) continue;
        for (0..rgb_samples) |c| {
            const i = x + c;
            const left: i16 = row[i - channels];
            const top: i16 = above[i];
            const corner: i16 = above[i - channels];
            const sample: i16 = row[i];
            const p = png_format.paeth(left, top, corner);
            up += @intFromBool(sample != top);
            sub += @intFromBool(sample != left);
            paeth += @intFromBool(sample != p);
        }
    }
    if (paeth + @divFloor(paeth, filter_switch_margin) < @min(up, sub)) return .paeth;
    if (sub + @divFloor(sub, filter_switch_margin) < up) return .sub;
    return .up;
}

fn filterPaeth(out: []u8, current: []const u8, above: []const u8) void {
    const half = @divExact(simd.byte_lanes, 2);
    const Bytes = @Vector(half, u8);
    const Wide = @Vector(half, i16);
    for (out[0..channels], current[0..channels], above[0..channels]) |*dst, a, b| dst.* = a -% b;
    var i: usize = channels;
    while (i + half <= out.len) : (i += half) {
        const left = i - channels;
        const a: Wide = @as(Bytes, current[left..][0..half].*);
        const b: Wide = @as(Bytes, above[i..][0..half].*);
        const c: Wide = @as(Bytes, above[left..][0..half].*);
        const da = @abs(b - c);
        const db = @abs(a - c);
        const dc = @abs(a + b - c - c);
        const predictor = @select(i16, da <= @min(db, dc), a, @select(i16, db <= dc, b, c));
        out[i..][0..half].* = @as(Bytes, current[i..][0..half].*) -% @as(Bytes, @intCast(predictor));
    }
    while (i < out.len) : (i += 1) {
        const a: i16 = current[i - channels];
        const b: i16 = above[i];
        const c: i16 = above[i - channels];
        out[i] = current[i] -% @as(u8, @intCast(png_format.paeth(a, b, c)));
    }
}

/// Test helper: decodes PNG bytes and expects them to hold these pixels.
fn expectDecodes(allocator: Allocator, bytes: []const u8, expected: []const value.Pixel) !void {
    const decoder = @import("decoder.zig");
    const memory = @import("codec_memory");
    const stb = @import("stb.zig");
    const header = try stb.probe(bytes);
    const decoded = try decoder.decode(allocator, bytes, header, value.max_decode_bytes);
    defer memory.freeBlock(@constCast(decoded.ptr));
    try std.testing.expectEqualSlices(value.Pixel, expected, decoded);
}

test "an encoded image starts with the PNG signature and ends with IEND" {
    const pixels = [_]value.Pixel{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 128 } };
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try encode(std.testing.allocator, .{ .width = 2, .height = 1, .pixels = &pixels }, &out.writer);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), png_format.signature));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), png_format.iend_type ++ "\xae\x42\x60\x82"));
}

test "each emitted chunk carries the PNG checksum" {
    const allocator = std.testing.allocator;
    const pixels = [_]value.Pixel{ .{ 32, 22, 8, 255 }, .{ 44, 27, 12, 70 } };
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    try encode(allocator, .{ .width = 2, .height = 1, .pixels = &pixels }, &out.writer);
    var chunks: png_format.Chunks = .{ .remaining = out.written()[png_format.signature.len..] };
    while (chunks.nextChecksums()) |checksums| {
        try std.testing.expectEqual(checksums.computed, checksums.stored);
    }
    try std.testing.expectEqual(0, chunks.remaining.len);
}

test "encoding releases each allocation on failure" {
    const attempt = struct {
        fn once(allocator: Allocator, image: Image) !void {
            var out: Writer.Allocating = .init(allocator);
            defer out.deinit();
            encode(allocator, image, &out.writer) catch |err| switch (err) {
                // The allocating writer reports its own allocation failure as a write failure.
                error.WriteFailed => return error.OutOfMemory,
                else => |other| return other,
            };
        }
    };
    const pixels: [4 * 4]value.Pixel = @splat(.{ 1, 2, 3, 255 });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, attempt.once, .{Image{ .width = 4, .height = 4, .pixels = &pixels }});
}

test "staged PNG rows preserve the predictor across two strip boundaries and a tail" {
    const Source = struct {
        image: Image,

        pub const staged = true;

        pub fn isOpaque(self: @This()) bool {
            return self.image.isOpaque();
        }

        pub fn row(self: @This(), y: usize, scratch: []value.Pixel) []const value.Pixel {
            const pixels = self.image.row(y);
            if (y % 2 == 1) return pixels;
            @memcpy(scratch, pixels);
            return scratch;
        }
    };

    const allocator = std.testing.allocator;
    const width = 17;
    const height = 2 * strip_rows + 3;
    var pixels: [width * height]value.Pixel = undefined;
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    for ([_]u8{ 255, 101 }) |alpha| {
        for (&pixels, 0..) |*pixel, i| {
            const x = i % width;
            const y = @divFloor(i, width);
            pixel.* = .{ @intCast(3 * x + y), @intCast(y * 7), @intCast(x * 7), alpha };
        }
        var streamed: Writer.Allocating = .init(allocator);
        defer streamed.deinit();
        var borrowed: Writer.Allocating = .init(allocator);
        defer borrowed.deinit();
        try encodeRows(null, allocator, image.size(), Source{ .image = image }, &streamed.writer);
        try encode(allocator, image, &borrowed.writer);
        try std.testing.expectEqualSlices(u8, borrowed.written(), streamed.written());
        try expectDecodes(allocator, streamed.written(), image.pixels);
    }
}

test "sheets below the parallel threshold use the serial encoder" {
    const allocator = std.testing.allocator;
    const width = 1025;
    const height = 1027;
    const pixels = try allocator.alloc(value.Pixel, width * height);
    defer allocator.free(pixels);
    for (pixels, 0..) |*pixel, i| {
        pixel.* = .{ @intCast(i % 179), @intCast(@divFloor(i, width) % 227), @intCast(i % 211), 255 };
    }
    const image: Image = .{ .width = width, .height = height, .pixels = pixels };
    try std.testing.expect(encodedRowBytes(width, .rgb) * height < parallel_min_bytes);
    const Source = struct {
        image: Image,

        pub const staged = true;

        pub fn isOpaque(_: @This()) bool {
            return true;
        }

        pub fn row(self: @This(), y: usize, _: []value.Pixel) []const value.Pixel {
            return self.image.row(y);
        }
    };
    var streamed: Writer.Allocating = .init(allocator);
    defer streamed.deinit();
    var serial: Writer.Allocating = .init(allocator);
    defer serial.deinit();
    try encodeRows(std.testing.io, allocator, image.size(), Source{ .image = image }, &streamed.writer);
    try encode(allocator, image, &serial.writer);
    try std.testing.expectEqualSlices(u8, serial.written(), streamed.written());
}

test "the strip image reaches the strip threshold opaque or not" {
    const size = @import("streams.zig").strip_size;
    for ([_]png_format.Color{ .rgb, .rgba }) |color| {
        try std.testing.expect(encodedRowBytes(size.width, color) * size.height >= parallel_min_bytes);
    }
}

test "a sheet above the strip threshold has the same bytes with or without an Io" {
    const allocator = std.testing.allocator;
    const streams = @import("streams.zig");
    const image = try streams.stripImage(allocator, 255);
    defer allocator.free(image.pixels);
    var outputs: [2]Writer.Allocating = .{ .init(allocator), .init(allocator) };
    defer for (&outputs) |*output| output.deinit();
    try encodeRows(std.testing.io, allocator, image.size(), BorrowedRows{ .image = image }, &outputs[0].writer);
    try encodeRows(null, allocator, image.size(), BorrowedRows{ .image = image }, &outputs[1].writer);
    try std.testing.expectEqualSlices(u8, outputs[0].written(), outputs[1].written());
}

test "a failing writer stops parallel strips and releases every buffer" {
    const allocator = std.testing.allocator;
    const streams = @import("streams.zig");
    const image = try streams.stripImage(allocator, 101);
    defer allocator.free(image.pixels);
    // Room for the header and part of the first strip only.
    var buffer: [64 * 1024]u8 = undefined;
    var output: Writer = .fixed(&buffer);
    try std.testing.expectError(error.WriteFailed, encodeRows(std.testing.io, allocator, image.size(), BorrowedRows{ .image = image }, &output));
}

test "a worker that fails while a failed encode waits makes the error EncodeFailedTwice" {
    const io = std.testing.io;
    const strips = struct {
        fn failed() zlib.CompressError!zlib.Strip.Result {
            return error.WriteFailed;
        }
        fn compressed() zlib.CompressError!zlib.Strip.Result {
            return .{ .bytes = &.{}, .adler = 1, .input_len = 0 };
        }
    };
    var both = [_]?StripTask{ io.async(strips.compressed, .{}), io.async(strips.failed, .{}) };
    try std.testing.expectEqual(error.EncodeFailedTwice, settle(io, &both, error.OutOfMemory));
    for (both) |slot| try std.testing.expect(slot == null);

    var one = [_]?StripTask{ io.async(strips.compressed, .{}), null };
    try std.testing.expectEqual(error.OutOfMemory, settle(io, &one, error.OutOfMemory));

    // The worker whose failure stopped the encode is not counted again.
    var buffer: [0]u8 = undefined;
    var output: Writer = .fixed(&buffer);
    var stream: zlib.StripStream = .{ .output = &output };
    var first = [_]?StripTask{ io.async(strips.failed, .{}), io.async(strips.compressed, .{}) };
    const failure = collect(io, &first[0], &stream);
    try std.testing.expectError(error.WriteFailed, failure);
    try std.testing.expectEqual(error.WriteFailed, settle(io, &first, error.WriteFailed));
}

test "overlapped strip compression reconstructs RGBA and RGB rows across worker reuse" {
    const allocator = std.testing.allocator;
    var output: Writer.Allocating = .init(allocator);
    defer output.deinit();
    const streams = @import("streams.zig");
    for ([_]u8{ 255, 101 }) |alpha| {
        const image = try streams.stripImage(allocator, alpha);
        defer allocator.free(image.pixels);
        output.clearRetainingCapacity();
        try encodeRows(std.testing.io, allocator, image.size(), BorrowedRows{ .image = image }, &output.writer);
        try expectDecodes(allocator, output.written(), image.pixels);
    }
}

test "strips copy a staged row that its source reuses" {
    const Source = struct {
        image: Image,
        reused: []value.Pixel,

        pub const staged = true;

        pub fn isOpaque(_: @This()) bool {
            return false;
        }

        pub fn row(self: @This(), y: usize, _: []value.Pixel) []const value.Pixel {
            @memcpy(self.reused, self.image.row(y));
            return self.reused;
        }
    };
    const allocator = std.testing.allocator;
    const width = 5;
    const height = 7;
    var pixels: [width * height]value.Pixel = undefined;
    for (&pixels, 0..) |*pixel, i| pixel.* = .{ @intCast(i * 7), @intCast(i * 5), @intCast(i), 200 };
    var reused: [width]value.Pixel = undefined;
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    try png_format.writeHeader(zlib.chunk, &out.writer, width, height, .rgba);
    try encodeStrips(null, allocator, image.size(), Source{ .image = image, .reused = &reused }, &out.writer, .rgba, 1);
    try zlib.chunk(&out.writer, png_format.iend_type, "");
    try expectDecodes(allocator, out.written(), image.pixels);
}

test {
    std.testing.refAllDecls(@This());
}
