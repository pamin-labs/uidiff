//! Matched rows, comparison bands, and alignment bounds.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../../value.zig");
const pixel = @import("../pixel.zig");
const Image = value.Image;

/// A pair of row ranges, with any surplus treated as one-sided.
pub const Band = struct {
    before: usize,
    after: usize,
    removed: usize,
    inserted: usize,
    /// A run paired by equal row keys, which the comparison confirms by its
    /// bytes, or a background row on the band's side for a spacing run or
    /// revealed content. A replacement pairs equal row counts: removed == inserted.
    mode: union(enum) { regular, hash_match, replacement, spacing: usize, element, revealed: usize } = .regular,
};

/// The source pixels available to refine hash-based row alignment.
pub const Sample = struct {
    pair: value.Pair,
    columns: pixel.ColumnRange,
};

/// The alignment's bounds, in device pixels, for identifying small scrolls
/// and replacements, and the sample whose pixels every refinement reads.
pub const Bounds = struct {
    /// The largest shift treated as a short scroll.
    scroll_px: usize,
    /// The row span within which a change counts as a local replacement.
    replacement_px: usize,
    /// Whether the changed columns are at most half the shared width, so
    /// unchanged columns beside them are evidence of a local overwrite.
    narrow_edit: bool = false,
    /// The pixels the keys were hashed from. Required: chrome, insertion,
    /// recolor and refinement checks read it. Borrowed for the duration of
    /// the alignment call.
    sample: *const Sample,
};

/// One run of exactly matched row keys.
pub const Match = struct {
    before: usize,
    after: usize,
    height: usize = 1,

    /// Gives the signed displacement of the run: after minus before.
    pub fn displacement(self: Match) isize {
        return value.displacement(self.before, self.after);
    }
};

/// Borrowed row hashes in image order.
pub const Keys = []const u64;

/// Bands from row alignment, and the row keys of both images they pair rows by.
pub const Aligned = struct {
    bands: []const Band,
    before: Keys,
    after: Keys,
};

/// The first row and the exclusive end of a gap on each side.
const GapBounds = struct {
    before_y: usize,
    after_y: usize,
    before_end: usize,
    after_end: usize,
};

/// One AES state.
const State = @Vector(state_bytes, u8);

const state_bytes = 16;
/// Independent AES chains in a row key, so the next chain's rounds can start
/// while the last one's are still in flight.
const key_chains = 8;
const chunk_bytes = key_chains * state_bytes;
/// Rounds after the fold, so the chain folded last is mixed before the key is
/// taken.
const final_rounds = 2;
/// The round key of every round that absorbs no row bytes: the first 128
/// fractional bits of pi.
const round_key = [2]u64{ 0x243f6a8885a308d3, 0x13198a2e03707344 };
/// Whether the target CPU has the Armv8 AES instructions, fixed at build time.
const has_aes = builtin.cpu.has(.aarch64, .aes);

/// Appends a non-empty row band into caller-provided storage.
pub fn append(bands: []Band, len: *usize, band: Band) void {
    if (band.removed == 0 and band.inserted == 0) return;
    // Each nonempty band consumes at least one distinct row across the two inputs.
    bands[len.*] = band;
    len.* += 1;
}

/// Gives the rows alignment pairs in order between bands[index - 1] and
/// bands[index], where the images' edges stand in for the bands past either
/// end of the list. It pairs as many rows as both sides hold, so removed ==
/// inserted.
pub fn gapBefore(bands: []const Band, index: usize, before_len: usize, after_len: usize) Band {
    const gap = gapBounds(bands, index, before_len, after_len);
    const count = @min(gap.before_end -| gap.before_y, gap.after_end -| gap.after_y);
    return .{ .before = gap.before_y, .after = gap.after_y, .removed = count, .inserted = count };
}

/// Gives the rows of the same gap that sit at the same index on both sides.
/// It is empty when the gap starts at the same row on both sides, since
/// gapBefore then pairs those rows already.
pub fn stationaryGap(bands: []const Band, index: usize, before_len: usize, after_len: usize) Band {
    const gap = gapBounds(bands, index, before_len, after_len);
    const top_y = @max(gap.before_y, gap.after_y);
    const count = if (gap.before_y == gap.after_y) 0 else @min(gap.before_end, gap.after_end) -| top_y;
    return .{ .before = top_y, .after = top_y, .removed = count, .inserted = count };
}

/// Finds the exclusive end after skipping stationary keys in the supplied range.
pub fn changedEnd(before: Keys, after: Keys, first: usize, limit: usize) usize {
    var end = limit;
    while (end > first and before[end - 1] == after[end - 1]) end -= 1;
    return end;
}

/// Hashes each row of the column span. Asserts output.len equals the image
/// height and left + width is at most its width.
pub fn keys(source: Image, left: usize, width: usize, output: []u64) void {
    for (output, 0..) |*key, y| key.* = rowKey(source.rowBytes(y, left, width));
}

/// Hashes one row segment into a 64-bit key that alignment compares only for
/// equality, so the hash may differ by target: AES rounds where the target CPU
/// has the Armv8 AES instructions, Wyhash elsewhere. Equal bytes give equal
/// keys. Different keys for different rows are likely, not guaranteed: on a
/// collision the alignment, and so the report, may differ between targets.
/// Each 16 bytes pass two rounds before their chain absorbs the next 16 or
/// folds, which separates accidental differences such as one flipped bit.
/// The rounds use fixed public keys, so the hash does not resist crafted
/// input, as Wyhash at seed 0 does not.
pub fn rowKey(bytes: []const u8) u64 {
    if (comptime !has_aes) return std.hash.Wyhash.hash(0, bytes);
    const key: State = @bitCast(round_key);
    var chains: [key_chains]State = undefined;
    for (&chains, 0..) |*chain, index| chain.* = wordState(index);
    var rest = bytes;
    while (rest.len >= chunk_bytes) : (rest = rest[chunk_bytes..]) {
        inline for (&chains, 0..) |*chain, index| chain.* = aesRound(aesRound(chain.*, rest[index * state_bytes ..][0..state_bytes].*), key);
    }
    while (rest.len >= state_bytes) : (rest = rest[state_bytes..]) chains[0] = aesRound(aesRound(chains[0], rest[0..state_bytes].*), key);
    if (rest.len != 0) {
        // Zero padding is unambiguous because the fold starts from the length.
        var tail: [state_bytes]u8 = @splat(0);
        @memcpy(tail[0..rest.len], rest);
        chains[1] = aesRound(aesRound(chains[1], tail), key);
    }
    var folded = wordState(bytes.len);
    for (chains) |chain| folded = aesRound(folded, aesRound(chain, key));
    for (0..final_rounds) |_| folded = aesRound(folded, key);
    const words: [2]u64 = @bitCast(folded);
    return words[0] ^ words[1];
}

fn wordState(word: u64) State {
    return @bitCast([2]u64{ word, 0 });
}

/// One AES round, AESE then AESMC: the data is XORed into the state before
/// SubBytes. std's Block.encrypt XORs its key after MixColumns instead, which
/// costs one more instruction per round. Assembly is the only way to name the
/// instructions; it reads and writes only its operand registers.
fn aesRound(state: State, data: State) State {
    comptime std.debug.assert(has_aes);
    return asm ("aese %[state].16b, %[data].16b\n\taesmc %[state].16b, %[state].16b"
        : [state] "=w" (-> State),
        : [_] "0" (state),
          [data] "w" (data),
    );
}

// The rows between bands[index - 1] and bands[index] on each side, with the
// images' edges past either end of the list.
fn gapBounds(bands: []const Band, index: usize, before_len: usize, after_len: usize) GapBounds {
    return .{
        .before_y = if (index == 0) 0 else bands[index - 1].before + bands[index - 1].removed,
        .after_y = if (index == 0) 0 else bands[index - 1].after + bands[index - 1].inserted,
        .before_end = if (index == bands.len) before_len else bands[index].before,
        .after_end = if (index == bands.len) after_len else bands[index].after,
    };
}

test "row hashes use the validated stride on one-pixel and final cropped rows" {
    const one = [_]value.Pixel{.{ 21, 22, 23, 255 }};
    var key: [1]u64 = undefined;
    keys(.{ .width = 1, .height = 1, .pixels = &one }, 0, 1, &key);
    try std.testing.expectEqual(rowKey(std.mem.sliceAsBytes(&one)), key[0]);
    var data: [10]value.Pixel = undefined;
    for (&data, 0..) |*p, i| p.* = .{ @intCast(i), 0, 0, 255 };
    var hashes: [2]u64 = undefined;
    keys(.{ .width = 5, .height = 2, .pixels = &data }, 2, 3, &hashes);
    try std.testing.expectEqual(rowKey(std.mem.sliceAsBytes(data[7..])), hashes[1]);
    try std.testing.expect(hashes[0] != hashes[1]);
}

test "row keys separate every one-bit change and every length" {
    // Long enough to pass through the chunk, single-state and tail steps.
    // Flipped rows are compared with each other, not only with the row, so
    // two differences that cancel where they meet would show.
    const length = 2 * chunk_bytes + state_bytes + 4;
    var row: [length]u8 = undefined;
    for (&row, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    var seen: [length * 8 + 1 + length]u64 = undefined;
    seen[0] = rowKey(&row);
    for (0..length * 8) |bit| {
        row[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        seen[1 + bit] = rowKey(&row);
        row[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    }
    const zeros: [length]u8 = @splat(0);
    for (0..length) |len| seen[1 + length * 8 + len] = rowKey(zeros[0..len]);
    std.mem.sort(u64, &seen, {}, std.sort.asc(u64));
    for (seen[1..], seen[0 .. seen.len - 1]) |key, previous| try std.testing.expect(key != previous);
    var copy: [length + 1]u8 = undefined;
    @memcpy(copy[1..], &row);
    try std.testing.expectEqual(rowKey(&row), rowKey(copy[1..]));
}

test "the gap before a band pairs as many rows as both sides hold" {
    const bands = [_]Band{
        .{ .before = 2, .after = 2, .removed = 3, .inserted = 3 },
        .{ .before = 9, .after = 6, .removed = 0, .inserted = 4 },
    };
    try std.testing.expectEqual(Band{ .before = 0, .after = 0, .removed = 2, .inserted = 2 }, gapBefore(&bands, 0, 20, 20));
    try std.testing.expectEqual(Band{ .before = 5, .after = 5, .removed = 1, .inserted = 1 }, gapBefore(&bands, 1, 20, 20));
    try std.testing.expectEqual(Band{ .before = 9, .after = 10, .removed = 10, .inserted = 10 }, gapBefore(&bands, 2, 19, 25));
}

test "the stationary gap holds the rows at the same index on both sides" {
    const bands = [_]Band{
        .{ .before = 2, .after = 2, .removed = 3, .inserted = 3 },
        .{ .before = 9, .after = 10, .removed = 0, .inserted = 1 },
    };
    try std.testing.expectEqual(@as(usize, 0), stationaryGap(&bands, 0, 20, 20).removed);
    try std.testing.expectEqual(Band{ .before = 11, .after = 11, .removed = 8, .inserted = 8 }, stationaryGap(&bands, 2, 19, 25));
    try std.testing.expectEqual(@as(usize, 0), stationaryGap(&bands, 2, 9, 25).removed);
}

test "the gap of an empty band list spans both images" {
    const gap = gapBefore(&.{}, 0, 5, 3);
    try std.testing.expectEqual(Band{ .before = 0, .after = 0, .removed = 3, .inserted = 3 }, gap);
}

test "trailing equal keys do not consume rows below the search floor" {
    const before = [_]u64{ 2, 4, 6, 8 };
    const after = [_]u64{ 3, 4, 6, 8 };
    try std.testing.expectEqual(@as(usize, 1), changedEnd(&before, &after, 0, 4));
    try std.testing.expectEqual(@as(usize, 2), changedEnd(&before, &after, 2, 4));
    try std.testing.expectEqual(@as(usize, 4), changedEnd(&before, &after, 4, 4));
}

test {
    std.testing.refAllDecls(@This());
}
