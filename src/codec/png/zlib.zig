//! Inflates PNG image data and deflates rows into checksummed chunks.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../../value.zig");
const memory = @import("codec_memory");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const zlib = @import("zlib_c");
const format = @import("png_format");

/// Allocation or output failures while compressing.
pub const CompressError = Allocator.Error || Writer.Error;

/// zlib-ng's streaming compressor. Each full output buffer becomes one
/// IDAT chunk, so the encoder needs no room for the whole compressed stream.
pub const Deflater = struct {
    stream: zlib.zng_stream,
    output: *Writer,
    out: []u8,

    /// Initializes zlib in place to write into the supplied chunk buffer.
    /// It fills self rather than returning a value because zlib's state
    /// points back at the stream, so self must not move until deinit; the
    /// allocator must outlive it too.
    pub fn init(self: *Deflater, allocator: *Allocator, output: *Writer, out: []u8) CompressError!void {
        self.* = .{ .stream = undefined, .output = output, .out = out };
        try initStream(&self.stream, allocator, window_bits);
        self.stream.next_out = out.ptr;
        self.stream.avail_out = @intCast(out.len);
    }

    /// Releases the zlib compressor through the allocator given to init.
    pub fn deinit(self: *Deflater) void {
        endStream(&self.stream);
        self.* = undefined;
    }

    /// Feeds more bytes into the compressed stream.
    pub fn write(self: *Deflater, bytes: []const u8) CompressError!void {
        self.stream.next_in = bytes.ptr;
        self.stream.avail_in = @intCast(bytes.len);
        while (self.stream.avail_in != 0) {
            if (zlib.zng_deflate(&self.stream, zlib.Z_NO_FLUSH) != zlib.Z_OK) return error.WriteFailed;
            if (self.stream.avail_out == 0) try self.emit();
        }
    }

    /// Finishes the stream and writes any remaining image data.
    pub fn finish(self: *Deflater) CompressError!void {
        self.stream.avail_in = 0;
        while (true) {
            const status = zlib.zng_deflate(&self.stream, zlib.Z_FINISH);
            if (status == zlib.Z_STREAM_END) break;
            if (status != zlib.Z_OK) return error.WriteFailed;
            if (self.stream.avail_out == 0) try self.emit();
        }
        if (self.stream.avail_out != self.out.len) try self.emit();
    }

    fn emit(self: *Deflater) Writer.Error!void {
        try chunk(self.output, format.idat_type, self.out[0 .. self.out.len - self.stream.avail_out]);
        self.stream.next_out = self.out.ptr;
        self.stream.avail_out = @intCast(self.out.len);
    }
};

/// One reusable compressor for byte-aligned strips of a shared zlib stream.
pub const Strip = struct {
    stream: zlib.zng_stream,

    /// How a strip ends: byte-aligned for the next strip, or the stream's last.
    pub const Flush = enum { sync, finish };

    /// One compressed strip, a slice of the caller's out buffer, with the
    /// Adler-32 and length of its input for StripStream to combine.
    pub const Result = struct {
        bytes: []const u8,
        adler: u32,
        input_len: usize,
    };

    /// Initializes zlib in place, as Deflater.init does and for its reason:
    /// self must not move until deinit, and the allocator must outlive it.
    pub fn init(self: *Strip, allocator: *Allocator) CompressError!void {
        try initStream(&self.stream, allocator, -window_bits);
    }

    /// Releases the compressor through the allocator given to init.
    pub fn deinit(self: *Strip) void {
        endStream(&self.stream);
        self.* = undefined;
    }

    /// Bytes compress may write for input_len input bytes with either flush.
    pub fn outputBound(input_len: usize) usize {
        // The upstream bound is for Z_FINISH. Z_SYNC_FLUSH ends with an
        // empty stored block and its byte-alignment padding.
        return zlib.zng_deflateBound(null, @intCast(input_len)) + 6;
    }

    /// Compresses input as one raw deflate strip, with history as its preset
    /// dictionary, into out, which holds outputBound(input.len) bytes. Any zlib
    /// failure, including a full out, is error.WriteFailed.
    pub fn compress(self: *Strip, history: []const u8, input: []const u8, out: []u8, flush: Flush) CompressError!Result {
        const stream = &self.stream;
        if (zlib.zng_deflateReset(stream) != zlib.Z_OK) return error.WriteFailed;
        if (history.len != 0 and zlib.zng_deflateSetDictionary(stream, history.ptr, @intCast(history.len)) != zlib.Z_OK) return error.WriteFailed;
        stream.next_in = input.ptr;
        stream.avail_in = @intCast(input.len);
        stream.next_out = out.ptr;
        stream.avail_out = @intCast(out.len);
        const status = zlib.zng_deflate(stream, if (flush == .finish) zlib.Z_FINISH else zlib.Z_SYNC_FLUSH);
        if (status != (if (flush == .finish) zlib.Z_STREAM_END else zlib.Z_OK) or stream.avail_in != 0 or stream.avail_out == 0) return error.WriteFailed;
        return .{
            .bytes = out[0 .. out.len - stream.avail_out],
            .adler = zlib.zng_adler32_z(1, input.ptr, input.len),
            .input_len = input.len,
        };
    }
};

/// Writes the zlib header, raw strips, and combined checksum into IDAT chunks.
pub const StripStream = struct {
    output: *Writer,
    adler: u32 = 1,

    /// Writes the zlib header as its own IDAT chunk.
    pub fn start(self: StripStream) Writer.Error!void {
        try chunk(self.output, format.idat_type, std.compress.flate.Container.zlib.header());
    }

    /// Writes a strip as an IDAT chunk and folds its checksum into the stream's.
    pub fn write(self: *StripStream, strip: Strip.Result) Writer.Error!void {
        self.adler = zlib.zng_adler32_combine(self.adler, strip.adler, @intCast(strip.input_len));
        try chunk(self.output, format.idat_type, strip.bytes);
    }

    /// Writes the combined Adler-32 checksum as the last IDAT chunk.
    pub fn finish(self: StripStream) Writer.Error!void {
        var footer: [adler_bytes]u8 = undefined;
        std.mem.writeInt(u32, &footer, self.adler, .big);
        try chunk(self.output, format.idat_type, &footer);
    }
};

/// Compressed bytes per IDAT chunk.
pub const chunk_bytes = 64 * 1024;

// Keep initialization and the inflate call in separate functions on ARM64
// Linux, which measured smaller with Zig 0.17.1; see PR #5. Re-measure on a
// Zig upgrade.
const inflate_call: std.builtin.CallModifier = if (builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux) .never_inline else .auto;

/// Bytes of the zlib stream header that precedes the raw deflate data.
pub const stream_header_bytes = std.compress.flate.Container.zlib.headerSize();
/// Bytes of the Adler-32 checksum that ends a zlib stream.
pub const adler_bytes = std.compress.flate.Container.zlib.footerSize();

const window_bits = 15;
const window_bytes = 1 << window_bits;

/// The uncompressed history carried into the next raw deflate strip. Less
/// than the whole window primes each strip with fewer bytes to hash, at the
/// cost of matches farther back; the change that set it records the measured
/// trade-off between CPU time and sheet bytes.
pub const strip_history_bytes = 8 * 1024;

comptime {
    std.debug.assert(strip_history_bytes <= window_bytes);
}

const memory_level = 8;

/// Writes one framed PNG chunk and its checksum.
pub fn chunk(output: *Writer, comptime kind: *const [4]u8, data: []const u8) Writer.Error!void {
    try output.writeInt(u32, std.math.cast(u32, data.len) orelse return error.WriteFailed, .big);
    try output.writeAll(kind);
    try output.writeAll(data);
    const tag_crc = zlib.zng_crc32_z(0, kind, kind.len);
    const checksum = zlib.zng_crc32_z(tag_crc, data.ptr, data.len);
    try output.writeInt(u32, checksum, .big);
}

/// Inflates contiguous IDAT chunks into the output a sink hands out. The
/// sink provides output(), the nonempty bytes the next inflate call may
/// write, at most maxInt(c_uint) of them; accept(len), which takes the first
/// len bytes of that output and returns false to refuse the stream; and
/// complete(), whether the ended stream filled the image. The caller has entered a decode allocation scope.
pub fn inflateRows(bytes: []const u8, sink: anytype) memory.Error!bool {
    // Match the legacy checksum policy, leaving unusual header/trailer splits
    // to that decoder. The zlib header bounds the raw dictionary to `window_bytes`.
    const Sink = @TypeOf(sink.*);
    if (!@hasDecl(Sink, "output") or !@hasDecl(Sink, "accept") or !@hasDecl(Sink, "complete"))
        @compileError("a PNG row sink must provide output(), accept(len) and complete()");
    var chunks: format.Chunks = .{ .remaining = bytes };
    const first = chunks.next() orelse return false;
    if (first.data.len < stream_header_bytes) return false;
    const cmf, const flg = first.data[0..stream_header_bytes].*;
    const declared_window_bits = windowBits(cmf);
    if (cmf & 15 != zlib.Z_DEFLATED or declared_window_bits > window_bits or flg & 32 != 0 or (@as(u16, cmf) * 256 + flg) % 31 != 0) return false;
    var stream: zlib.zng_stream = std.mem.zeroes(zlib.zng_stream);
    stream.zalloc = zalloc;
    stream.zfree = zfree;
    switch (@call(inflate_call, initInflate, .{ &stream, declared_window_bits })) {
        zlib.Z_OK => {},
        zlib.Z_MEM_ERROR => return memory.failure(),
        else => return false,
    }
    const success = consumeIdats(&chunks, first.data, sink, &stream);
    const closed = zlib.zng_inflateEnd(&stream) == zlib.Z_OK;
    return (try success) and closed;
}

fn consumeIdats(chunks: *format.Chunks, first: []const u8, sink: anytype, stream: *zlib.zng_stream) memory.Error!bool {
    var src = first;
    var head: usize = stream_header_bytes;
    while (true) {
        const available = src.len;
        const tail: usize = if (chunks.remaining.len == 0) adler_bytes else 0;
        if (available < head + tail) return false;
        stream.next_in = src[head..].ptr;
        // The chunk length originates in a validated u32 PNG length.
        stream.avail_in = @intCast(available - head - tail);
        while (true) {
            const space = sink.output();
            std.debug.assert(space.len != 0);
            stream.next_out = space.ptr;
            // The sink contract bounds the output to a c_uint; the cast checks it.
            stream.avail_out = @intCast(space.len);
            const status = @call(inflate_call, inflateBlock, .{stream});
            switch (status) {
                zlib.Z_OK, zlib.Z_STREAM_END, zlib.Z_BUF_ERROR => {},
                zlib.Z_MEM_ERROR => return memory.failure(),
                else => return false,
            }
            if (!sink.accept(space.len - stream.avail_out)) return false;
            if (status == zlib.Z_STREAM_END) return sink.complete();
            if (stream.avail_out != 0 and stream.avail_in == 0) break;
            if (status == zlib.Z_BUF_ERROR) return false;
        }
        const next = chunks.next() orelse return false;
        src = next.data;
        head = 0;
    }
}

/// The base-2 logarithm of the window a zlib header's CMF byte declares:
/// its CINFO field, the high four bits, plus 8 (RFC 1950).
fn windowBits(cmf: u8) u8 {
    return (cmf >> 4) + 8;
}

fn initInflate(stream: *zlib.zng_stream, bits: u8) c_int {
    // A negative window size selects a raw deflate stream.
    return zlib.zng_inflateInit2(stream, -@as(c_int, bits));
}

fn inflateBlock(stream: *zlib.zng_stream) c_int {
    return zlib.zng_inflate(stream, zlib.Z_NO_FLUSH);
}

fn initStream(stream: *zlib.zng_stream, allocator: *Allocator, window: c_int) CompressError!void {
    stream.* = std.mem.zeroes(zlib.zng_stream);
    stream.zalloc = zalloc;
    stream.zfree = zfree;
    stream.@"opaque" = allocator;
    switch (zlib.zng_deflateInit2(stream, zlib.UIDIFF_PNG_COMPRESSION_LEVEL, zlib.Z_DEFLATED, window, memory_level, zlib.Z_DEFAULT_STRATEGY)) {
        zlib.Z_OK => {},
        zlib.Z_MEM_ERROR => return error.OutOfMemory,
        else => return error.WriteFailed,
    }
}

fn endStream(stream: *zlib.zng_stream) void {
    const status = zlib.zng_deflateEnd(stream);
    // A failing output writer or a sync-flushed strip leaves the stream unfinished.
    std.debug.assert(status == zlib.Z_OK or status == zlib.Z_DATA_ERROR);
}

fn zalloc(context: ?*anyopaque, items: c_uint, size: c_uint) callconv(.c) ?*anyopaque {
    const bytes = std.math.mul(usize, items, size) catch return null;
    // Inflate has no context and charges the active decoder budget. Deflate
    // supplies an allocator pointer that stays valid until deflateEnd.
    const owner = context orelse return memory.uidiff_codec_malloc(bytes);
    const allocator: *const Allocator = @ptrCast(@alignCast(owner));
    const block = memory.allocBlock(allocator.*, bytes) orelse return null;
    if (builtin.mode == .debug) @memset(block, undefined);
    return block.ptr;
}

fn zfree(context: ?*anyopaque, address: ?*anyopaque) callconv(.c) void {
    if (context == null) {
        memory.uidiff_codec_free(address);
    } else {
        memory.freeBlock(address);
    }
}

test "strip checksums describe the uncompressed bytes in stream order" {
    const first = "the first strip contains repeated input";
    const second = "repeated input in the second strip";
    var backing = std.testing.allocator;
    var strip: Strip = undefined;
    try strip.init(&backing);
    defer strip.deinit();
    var compressed: [512]u8 = undefined;
    var chunks: Writer.Allocating = .init(backing);
    defer chunks.deinit();
    var stream: StripStream = .{ .output = &chunks.writer };
    try stream.start();
    try stream.write(try strip.compress(&.{}, first, &compressed, .sync));
    try stream.write(try strip.compress(first, second, &compressed, .finish));
    try stream.finish();
    try std.testing.expectEqual(std.hash.Adler32.hash(first ++ second), stream.adler);
    const footer = chunks.written()[chunks.written().len - (adler_bytes + @sizeOf(u32)) ..][0..adler_bytes];
    try std.testing.expectEqual(stream.adler, std.mem.readInt(u32, footer, .big));
}

test "a reused strip compresses as a fresh one does" {
    // Matching reads up to a match length past the data in the window; a
    // reused stream must find there only bytes it wrote for this strip, or
    // a strip's output would depend on which worker compressed it.
    var backing = std.testing.allocator;
    var fresh: Strip = undefined;
    try fresh.init(&backing);
    defer fresh.deinit();
    var reused: Strip = undefined;
    try reused.init(&backing);
    defer reused.deinit();
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    const allocator = std.testing.allocator;
    // Inputs longer than twice the window reach nothing new.
    const window = 2 * window_bytes;
    const history = try allocator.alloc(u8, strip_history_bytes);
    defer allocator.free(history);
    const previous = try allocator.alloc(u8, window);
    defer allocator.free(previous);
    const input = try allocator.alloc(u8, window);
    defer allocator.free(input);
    const expected = try allocator.alloc(u8, Strip.outputBound(window));
    defer allocator.free(expected);
    const actual = try allocator.alloc(u8, Strip.outputBound(window));
    defer allocator.free(actual);
    for (previous) |*byte| byte.* = 'a' + random.uintLessThan(u8, 3);
    for (0..8) |_| {
        for (history) |*byte| byte.* = 'a' + random.uintLessThan(u8, 3);
        const len = random.intRangeAtMost(usize, 8, input.len);
        for (input[0..len]) |*byte| byte.* = 'a' + random.uintLessThan(u8, 3);
        const want = try fresh.compress(history, input[0..len], expected, .sync);
        _ = try reused.compress(history, previous, actual, .sync);
        const got = try reused.compress(history, input[0..len], actual, .sync);
        try std.testing.expectEqualSlices(u8, want.bytes, got.bytes);
    }
}

test {
    std.testing.refAllDecls(@This());
}
