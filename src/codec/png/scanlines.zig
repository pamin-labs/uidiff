//! Reconstructs bounded noninterlaced 8-bit PNG scanlines with zlib-ng.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("../../value.zig");
const types = @import("../types.zig");
const format = @import("png_format");
const memory = @import("codec_memory");
const zlib = @import("zlib.zig");
const simd = @import("simd.zig");

const Filter = format.Filter;
const scanline_bytes = simd.scanline_bytes;
const rgb_block_bytes = simd.rgb_block_bytes;
const ByteSpan = struct { start: usize, length: usize };
const Block = @Vector(scanline_bytes, u8);
const BlockBytes = [scanline_bytes]u8;

/// Color types accepted by the noninterlaced 8-bit decoder.
pub const Profile = enum(u8) {
    gray = @backingInt(format.Color.gray),
    rgb = @backingInt(format.Color.rgb),
    indexed = @backingInt(format.Color.indexed),
    rgba = @backingInt(format.Color.rgba),

    comptime {
        for (std.enums.values(Profile)) |profile| {
            std.debug.assert(std.enums.fromInt(format.Color, @backingInt(profile)) != null);
        }
    }

    /// The PNG color type this profile decodes.
    pub fn color(self: Profile) format.Color {
        // Every profile's value is a color type's, as the block above asserts.
        return @fromBackingInt(@backingInt(self));
    }

    /// Samples per pixel in a scanline of this profile.
    pub fn samples(self: Profile) usize {
        return self.color().samples();
    }
};

const Chunks = struct {
    idat: ByteSpan,
    palette: []const value.Pixel,
};

/// The one-sample profiles whose rows expand through a sample row: gray, or
/// indexed with its palette.
const SampleColor = union(enum) {
    gray,
    indexed: []const value.Pixel,

    /// The PNG color type of these samples: that of the profile of the same name.
    fn color(self: SampleColor) format.Color {
        return switch (self) {
            inline else => |_, name| profileColor(@tagName(name)),
        };
    }
};

const Samples = struct {
    current: []u8,
    previous: []u8,
    color: SampleColor,

    fn expand(self: *const Samples, dst: []u8) bool {
        const pixels = std.mem.bytesAsSlice(value.Pixel, dst);
        switch (self.color) {
            .gray => for (pixels, self.current) |*out, gray| {
                out.* = .{ gray, gray, gray, 255 };
            },
            .indexed => |palette| for (pixels, self.current) |*out, index| {
                if (index >= palette.len) return false;
                out.* = palette[index];
            },
        }
        return true;
    }
};

/// The samples of a profile that the row path expands into RGBA pixels.
const RowSamples = union(enum) {
    rgb,
    mapped: SampleColor,

    /// The PNG color type of these samples: that of the profile named by the
    /// tag, or by the mapped sample color's tag.
    fn color(self: RowSamples) format.Color {
        return switch (self) {
            .mapped => |mapped| mapped.color(),
            inline else => |_, name| profileColor(@tagName(name)),
        };
    }
};

const Expansion = union(enum) { rgb: []u8, samples: Samples };

/// Inflates into scratch, then unfilters and expands each row into the pixels.
const Rows = struct {
    pixels: []u8,
    inflated: []u8,
    partial: []u8,
    expansion: Expansion,
    stride: usize,
    used: usize = 0,
    written: usize = 0,

    /// The scratch buffer the next inflate call writes into.
    pub fn output(self: *const Rows) []u8 {
        return self.inflated;
    }

    /// Unfilters the complete rows in the first len inflated bytes and keeps
    /// a partial row for the next call; false refuses the stream.
    pub fn accept(self: *Rows, len: usize) bool {
        return self.consume(self.inflated[0..len]);
    }

    /// Whether every row was written and no partial row is left.
    pub fn complete(self: *const Rows) bool {
        return self.written == self.pixels.len and self.used == 0;
    }

    fn consume(self: *Rows, inflated: []const u8) bool {
        var raw = inflated;
        while (raw.len != 0) {
            if (self.used == 0 and raw.len >= self.partial.len) {
                if (!self.write(raw[0..self.partial.len])) return false;
                raw = raw[self.partial.len..];
                continue;
            }
            const take = @min(raw.len, self.partial.len - self.used);
            @memcpy(self.partial[self.used..][0..take], raw[0..take]);
            self.used += take;
            raw = raw[take..];
            if (self.used == self.partial.len) {
                if (!self.write(self.partial)) return false;
                self.used = 0;
            }
        }
        return true;
    }

    fn write(self: *Rows, raw: []const u8) bool {
        if (self.written == self.pixels.len) return false;
        const filter = std.enums.fromInt(Filter, raw[0]) orelse return false;
        const dst = self.pixels[self.written..][0..self.stride];
        const above = if (self.written == 0) null else self.pixels[self.written - self.stride ..][0..self.stride];
        const residue = raw[1..];
        switch (self.expansion) {
            .rgb => |expanded| {
                expandRgb(expanded, residue);
                unfilter(channels, dst, expanded, above, filter);
                setOpaque(dst);
            },
            .samples => |*samples| {
                unfilter(1, samples.current, residue, if (above == null) null else samples.previous, filter);
                if (!samples.expand(dst)) return false;
                std.mem.swap([]u8, &samples.current, &samples.previous);
            },
        }
        self.written += self.stride;
        return true;
    }
};

/// Inflates RGBA8 rows straight into the pixel buffer and unfilters each row
/// in place once inflate has written all of it. Row y's filtered bytes start
/// y + 1 bytes after its pixels, past one filter byte per row up to its own,
/// so unfiltering forward overwrites only bytes it has already read.
const InPlace = struct {
    /// The filtered rows and one spare byte.
    buffer: []u8,
    width: usize,
    height: usize,
    /// Filtered bytes inflate has written.
    inflated: usize = 0,
    /// Rows unfiltered into pixels.
    unfiltered: usize = 0,

    /// The buffer past the inflated bytes, at most in_place_step of it.
    pub fn output(self: *const InPlace) []u8 {
        const rest = self.buffer[self.inflated..];
        return rest[0..@min(in_place_step, rest.len)];
    }

    /// Counts len more inflated bytes and unfilters each row they complete;
    /// false refuses bytes past the last row or an unknown filter.
    pub fn accept(self: *InPlace, len: usize) bool {
        self.inflated += len;
        const stride = self.width * channels;
        const row_bytes = format.filteredRowBytes(self.width, .rgba);
        if (self.inflated > self.height * row_bytes) return false;
        const ready = @divFloor(self.inflated, row_bytes);
        while (self.unfiltered < ready) : (self.unfiltered += 1) {
            const y = self.unfiltered;
            const at = y * row_bytes;
            const filter = std.enums.fromInt(Filter, self.buffer[at]) orelse return false;
            const above: ?[]const u8 = if (y == 0) null else self.buffer[(y - 1) * stride ..][0..stride];
            unfilter(channels, self.buffer[y * stride ..][0..stride], self.buffer[at + 1 ..][0..stride], above, filter);
        }
        return true;
    }

    /// Whether every row was unfiltered.
    pub fn complete(self: *const InPlace) bool {
        // accept refuses past the last row, so every row means every byte.
        return self.unfiltered == self.height;
    }
};

/// Bytes per decoded pixel: an RGBA scanline's samples, which the in-place
/// path unfilters straight into the pixels.
const channels = format.Color.rgba.samples();
comptime {
    std.debug.assert(channels == @sizeOf(value.Pixel));
}
const rgb_samples = format.Color.rgb.samples();
// The larger span amortizes dictionary updates on Apple silicon; see
// PR #116.
const inflate_bytes = if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) 64 * 1024 else 32 * 1024;
/// Inflate output per call when inflating in place. Larger steps update
/// zlib's window less often; smaller ones unfilter rows sooner after inflate
/// writes them, while they are more likely still in cache. The cache side is
/// not measured: this step was measured faster than one unbounded call, and
/// no other step size was measured.
pub const in_place_step = 256 * 1024;

/// Recognizes a noninterlaced 8-bit profile from its IHDR fields.
pub fn streamingProfile(header: format.Ihdr) ?Profile {
    if (header.depth != format.sample_depth or header.compression_method != 0 or header.filter_method != 0 or header.interlace_method != 0) return null;
    return std.enums.fromInt(Profile, header.color);
}

/// Decodes a validated size into codec-budget-owned pixels, or returns null
/// if the legacy decoder should try.
pub fn decode(bytes: []const u8, size: value.Size) memory.Error!?[]value.Pixel {
    const header = format.Ihdr.read(bytes) orelse return null;
    const profile = streamingProfile(header) orelse return null;
    var palette: [format.max_palette_entries]value.Pixel = undefined;
    // Outlining keeps the chunk walk out of the file decoder. On Zig 0.17.1
    // it measured smaller on aarch64-linux-musl and aarch64-windows than
    // automatic inlining; see PR #5. Re-measure on a Zig upgrade.
    const chunks = @call(if (builtin.cpu.arch == .aarch64) .never_inline else .auto, collectChunks, .{ bytes, profile, &palette }) orelse return null;
    if (size.width != header.width or size.height != header.height) return null;
    const idat = bytes[chunks.idat.start..][0..chunks.idat.length];
    const samples: RowSamples = switch (profile) {
        .rgba => return decodeInPlace(idat, size),
        .rgb => .rgb,
        .gray => .{ .mapped = .gray },
        .indexed => .{ .mapped = .{ .indexed = chunks.palette } },
    };
    return decodeRows(idat, size, samples);
}

fn decodeInPlace(idat: []const u8, size: value.Size) memory.Error!?[]value.Pixel {
    // The spare byte keeps the output nonempty once the rows are full, so
    // the stream's end may still arrive in a later IDAT chunk, while a
    // longer stream writes into it and is refused. The buffer keeps the
    // filter bytes and the spare past the pixels until it is freed.
    const buffer = memory.allocBytes(size.height * format.filteredRowBytes(size.width, .rgba) + 1) orelse return memory.failure();
    var keep = false;
    defer if (!keep) memory.uidiff_codec_free(buffer.ptr);
    var rows: InPlace = .{ .buffer = buffer, .width = size.width, .height = size.height };
    if (!try zlib.inflateRows(idat, &rows)) return null;
    keep = true;
    return std.mem.bytesAsSlice(value.Pixel, buffer[0..types.pixelBytes(size)]);
}

fn decodeRows(idat: []const u8, size: value.Size, samples: RowSamples) memory.Error!?[]value.Pixel {
    const width = size.width;
    const stride = width * channels;
    const input_bytes = format.filteredRowBytes(width, samples.color());
    const expansion_bytes = switch (samples) {
        .rgb => stride,
        .mapped => 2 * width,
    };
    // Inflate writes the whole accepted pixel buffer. Scratch is consumed only
    // through rows written by inflate, the split-row copy or the unfilter.
    const pixels = memory.allocBytes(types.pixelBytes(size)) orelse return memory.failure();
    var keep = false;
    defer if (!keep) memory.uidiff_codec_free(pixels.ptr);
    const scratch = memory.allocBytes(inflate_bytes + input_bytes + expansion_bytes) orelse return memory.failure();
    defer memory.uidiff_codec_free(scratch.ptr);
    const expansion = scratch[inflate_bytes + input_bytes ..];
    var rows: Rows = .{
        .pixels = pixels,
        .inflated = scratch[0..inflate_bytes],
        .partial = scratch[inflate_bytes..][0..input_bytes],
        .expansion = switch (samples) {
            .rgb => .{ .rgb = expansion },
            .mapped => |mapped| .{ .samples = .{ .current = expansion[0..width], .previous = expansion[width..], .color = mapped } },
        },
        .stride = stride,
    };
    if (!try zlib.inflateRows(idat, &rows)) return null;
    keep = true;
    return std.mem.bytesAsSlice(value.Pixel, pixels);
}

fn collectChunks(bytes: []const u8, profile: Profile, palette: *[format.max_palette_entries]value.Pixel) ?Chunks {
    if (format.header_end > bytes.len) return null;
    var chunks: format.Chunks = .{ .remaining = bytes[format.header_end..] };
    var range: ?ByteSpan = null;
    var palette_len: usize = 0;
    var has_alpha = false;
    var start = format.header_end;
    while (chunks.next()) |chunk| {
        // Each successful iterator step advances within the original bytes.
        const end = bytes.len -% chunks.remaining.len;
        const size = chunk.data.len;
        const kind = chunk.kind;
        switch (tag(&kind)) {
            tag(format.idat_type) => {
                if (profile == .indexed and palette_len == 0) return null;
                if (range) |prior| {
                    if (prior.start + prior.length != start) return null;
                    range = .{ .start = prior.start, .length = end - prior.start };
                } else range = .{ .start = start, .length = end - start };
            },
            tag(format.iend_type) => {
                if (size != 0) return null;
                return .{ .idat = range orelse return null, .palette = palette[0..palette_len] };
            },
            tag(format.plte_type) => {
                if (profile != .indexed or range != null or palette_len != 0) return null;
                if (size == 0 or size % format.palette_entry_bytes != 0 or size > palette.len * format.palette_entry_bytes) return null;
                const data = chunk.data;
                palette_len = @divExact(size, format.palette_entry_bytes);
                for (palette[0..palette_len], std.mem.bytesAsSlice([format.palette_entry_bytes]u8, data)) |*pixel, rgb| {
                    pixel.* = rgb ++ [1]u8{255};
                }
            },
            tag(format.trns_type) => {
                if (profile != .indexed or range != null or has_alpha or palette_len == 0 or size > palette_len) return null;
                const data = chunk.data;
                for (palette[0..size], data) |*pixel, alpha| pixel[3] = alpha;
                has_alpha = true;
            },
            tag(format.actl_type) => return null,
            else => if (kind[0] & 32 == 0) return null,
        }
        start = end;
    }
    return null;
}

/// The PNG color type of the profile named `name`.
fn profileColor(comptime name: []const u8) format.Color {
    return comptime @field(Profile, name).color();
}

/// Reads a chunk tag as one integer, so a switch matches it.
fn tag(name: *const [4]u8) u32 {
    return @bitCast(name.*);
}

/// Reconstructs one row. dst may overlap src only by starting at or before
/// it: each step reads its source bytes before it writes the destination
/// bytes at the same offsets, and never reads a source byte behind them.
/// above never overlaps dst.
fn unfilter(comptime lanes: usize, dst: []u8, src: []const u8, above: ?[]const u8, filter: Filter) void {
    std.debug.assert(@intFromPtr(dst.ptr) <= @intFromPtr(src.ptr) or @intFromPtr(dst.ptr) >= @intFromPtr(src.ptr) + src.len);
    switch (filter) {
        .none => @memmove(dst, src),
        .sub => sub(lanes, dst, src),
        .up => if (above) |up| addUp(dst, src, up) else @memmove(dst, src),
        .average => average(lanes, dst, src, above),
        .paeth => if (above) |up| paeth(lanes, dst, src, up) else sub(lanes, dst, src),
    }
}

fn sub(comptime lanes: usize, dst: []u8, src: []const u8) void {
    const end = dst.len - dst.len % scanline_bytes;
    var carry: Block = @splat(0);
    for (blocks(dst[0..end]), blocks(src[0..end])) |*out, *raw| {
        carry = prefixAdd(lanes, out, raw, carry);
    }
    var left: @Vector(lanes, u8) = @as(BlockBytes, carry)[0..lanes].*;
    for (std.mem.bytesAsSlice([lanes]u8, dst[end..]), std.mem.bytesAsSlice([lanes]u8, src[end..])) |*out, raw| {
        left +%= raw;
        out.* = left;
    }
}

fn addUp(dst: []u8, src: []const u8, up: []const u8) void {
    const end = dst.len - dst.len % scanline_bytes;
    for (blocks(dst[0..end]), blocks(src[0..end]), blocks(up[0..end])) |*out, raw, prev| {
        out.* = @as(Block, raw) +% prev;
    }
    for (dst[end..], src[end..], up[end..]) |*out, raw, prev| out.* = raw +% prev;
}

fn average(comptime lanes: usize, dst: []u8, src: []const u8, above: ?[]const u8) void {
    const pixels = std.mem.bytesAsSlice([lanes]u8, dst);
    const residuals = std.mem.bytesAsSlice([lanes]u8, src);
    var left: @Vector(lanes, u8) = @splat(0);
    if (above) |prev| {
        for (pixels, residuals, std.mem.bytesAsSlice([lanes]u8, prev)) |*out, raw, up| {
            left = averagePixel(lanes, left, up, raw);
            out.* = left;
        }
    } else {
        for (pixels, residuals) |*out, raw| {
            left = averagePixel(lanes, left, @splat(0), raw);
            out.* = left;
        }
    }
}

fn averagePixel(comptime lanes: usize, left: @Vector(lanes, u8), up: @Vector(lanes, u8), raw: @Vector(lanes, u8)) @Vector(lanes, u8) {
    const wide_left: @Vector(lanes, i16) = @intCast(left);
    const wide_up: @Vector(lanes, i16) = @intCast(up);
    return raw +% @as(@Vector(lanes, u8), @intCast((wide_left + wide_up) >> @splat(1)));
}

fn paethPixel(comptime lanes: usize, lhs: @Vector(lanes, u8), up: @Vector(lanes, u8), upper_left: @Vector(lanes, u8)) @Vector(lanes, u8) {
    const Wide = @Vector(lanes, i16);
    const left: Wide = @intCast(lhs);
    const upper: Wide = @intCast(up);
    const diagonal: Wide = @intCast(upper_left);
    const low = @min(left, upper);
    const high = @max(left, upper);
    const threshold = @as(Wide, @splat(3)) * diagonal - (left + upper);
    const middle = @select(i16, high <= threshold, low, diagonal);
    const prediction = @select(i16, threshold <= low, high, middle);
    // Paeth selects one of the three input bytes.
    return @intCast(prediction);
}

fn paeth(comptime lanes: usize, dst: []u8, src: []const u8, above: []const u8) void {
    const Sample = @Vector(lanes, u8);
    var upper_left: Sample = above[0..lanes].*;
    var left = upper_left +% @as(Sample, src[0..lanes].*);
    dst[0..lanes].* = left;

    var out = dst[lanes..];
    var raw = src[lanes..];
    var up = above[lanes..];
    while (out.len != 0) {
        const corner = repeatSample(lanes, upper_left);
        if (out.len >= scanline_bytes and @reduce(.And, @as(Block, up[0..scanline_bytes].*) == corner)) {
            // Over a flat row above, Paeth predicts the left sample: keep the
            // carry in a vector for the whole run.
            var carry = repeatSample(lanes, left);
            var i: usize = 0;
            while (true) {
                carry = prefixAdd(lanes, out[i..][0..scanline_bytes], raw[i..][0..scanline_bytes], carry);
                i += scanline_bytes;
                if (out.len - i < scanline_bytes or !@reduce(.And, @as(Block, up[i..][0..scanline_bytes].*) == corner)) break;
            }
            left = @as(BlockBytes, carry)[0..lanes].*;
            out = out[i..];
            raw = raw[i..];
            up = up[i..];
            continue;
        }
        const upper: Sample = up[0..lanes].*;
        left = @as(Sample, raw[0..lanes].*) +% paethPixel(lanes, left, upper, upper_left);
        upper_left = upper;
        out[0..lanes].* = left;
        out = out[lanes..];
        raw = raw[lanes..];
        up = up[lanes..];
    }
}

fn blocks(bytes: anytype) @TypeOf(std.mem.bytesAsSlice(BlockBytes, bytes)) {
    return std.mem.bytesAsSlice(BlockBytes, bytes);
}

fn repeatSample(comptime lanes: usize, sample: @Vector(lanes, u8)) Block {
    const mask = comptime mask: {
        var indices: [scanline_bytes]i32 = undefined;
        for (&indices, 0..) |*index, i| index.* = @intCast(i % lanes);
        break :mask indices;
    };
    return @shuffle(u8, sample, undefined, mask);
}

fn prefixAdd(comptime lanes: usize, dst: *BlockBytes, src: *const BlockBytes, carry: Block) Block {
    const zero: Block = @splat(0);
    var v: Block = src.*;
    comptime var shift = lanes;
    inline while (shift < scanline_bytes) : (shift *= 2) {
        const mask = comptime mask: {
            var indices: [scanline_bytes]i32 = undefined;
            for (&indices, 0..) |*index, i| index.* = if (i < shift) @intCast(i) else -1 - @as(i32, @intCast(i - shift));
            break :mask indices;
        };
        v +%= @shuffle(u8, zero, v, mask);
    }
    v +%= carry;
    dst.* = v;
    return repeatSample(lanes, @as(BlockBytes, v)[scanline_bytes - lanes ..][0..lanes].*);
}

fn expandRgb(dst: []u8, src: []const u8) void {
    const end = src.len - src.len % rgb_block_bytes;
    // end is a whole number of RGB blocks, each a whole number of RGB pixels.
    const rgb_end = @divExact(end, rgb_samples) * channels;
    const zero: @Vector(4, u8) = @splat(0);
    for (blocks(dst[0..rgb_end]), std.mem.bytesAsSlice([rgb_block_bytes]u8, src[0..end])) |*out, raw| {
        const rgb: @Vector(rgb_block_bytes, u8) = raw;
        out.* = @shuffle(u8, rgb, zero, @Vector(scanline_bytes, i32){
            0, 1, 2, -1, 3, 4, 5, -1, 6, 7, 8, -1, 9, 10, 11, -1,
        });
    }
    for (std.mem.bytesAsSlice(value.Pixel, dst[rgb_end..]), std.mem.bytesAsSlice([rgb_samples]u8, src[end..])) |*out, raw| {
        out.* = raw ++ [1]u8{0};
    }
}

fn setOpaque(dst: []u8) void {
    const alpha = repeatSample(channels, .{ 0, 0, 0, 255 });
    const end = dst.len - dst.len % scanline_bytes;
    for (blocks(dst[0..end])) |*out| out.* = @as(Block, out.*) | alpha;
    for (std.mem.bytesAsSlice(value.Pixel, dst[end..])) |*out| out[3] = 255;
}

test "RGBA8 rows unfilter in place under every filter as into a separate row" {
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    // Widths around the vector block, and shifts below and past it.
    const max_stride = 3 * scanline_bytes + channels;
    const max_shift = 2 * scanline_bytes + 1;
    var above: [max_stride]u8 = undefined;
    var src: [max_stride]u8 = undefined;
    var expected: [max_stride]u8 = undefined;
    var shared: [max_shift + max_stride]u8 = undefined;
    // A row above that repeats one pixel sends Paeth down its flat-row branch.
    const Above = enum { none, varied, flat };
    for ([_]usize{ channels, scanline_bytes, max_stride }) |stride| {
        for ([_]usize{ 1, channels + 1, max_shift }) |shift| {
            for (std.enums.values(Filter)) |filter| {
                for (std.enums.values(Above)) |kind| {
                    random.bytes(&src);
                    switch (kind) {
                        .none, .varied => random.bytes(&above),
                        .flat => for (std.mem.bytesAsSlice([channels]u8, &above)) |*pixel| {
                            pixel.* = .{ 9, 80, 151, 222 };
                        },
                    }
                    const up: ?[]const u8 = if (kind == .none) null else above[0..stride];
                    unfilter(channels, expected[0..stride], src[0..stride], up, filter);
                    @memcpy(shared[shift..][0..stride], src[0..stride]);
                    unfilter(channels, shared[0..stride], shared[shift..][0..stride], up, filter);
                    try std.testing.expectEqualSlices(u8, expected[0..stride], shared[0..stride]);
                }
            }
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
