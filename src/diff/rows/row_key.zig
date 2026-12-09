//! Row keys: the 64-bit hash of a row run that alignment pairs rows by.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../../value.zig");
const Image = value.Image;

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

/// Hashes each row of an image across the columns. Asserts output.len
/// equals the image height and the columns lie within its width.
pub fn keys(image: Image, columns: value.ColumnRange, output: []u64) void {
    std.debug.assert(output.len == image.height);
    for (output, 0..) |*key, y| key.* = rowKey(image.rowBytes(y, columns.x, columns.width));
}

/// Hashes one row run into a 64-bit key that alignment compares only for
/// equality, so the hash may differ by target: AES rounds where the target CPU
/// has the Armv8 AES instructions, Wyhash elsewhere. Equal bytes give equal
/// keys. Different keys for different rows are likely, not guaranteed: on a
/// collision the alignment, and so the report, may differ between targets.
/// Each 16 bytes pass two rounds before their chain absorbs the next 16 or
/// folds, which separates accidental differences such as one flipped bit.
/// The rounds use fixed public keys, so the hash does not resist crafted
/// input, as Wyhash at seed 0 does not.
fn rowKey(bytes: []const u8) u64 {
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

test "row hashes use the validated stride on one-pixel and final cropped rows" {
    const one = [_]value.Pixel{.{ 21, 22, 23, 255 }};
    var key: [1]u64 = undefined;
    keys(.{ .width = 1, .height = 1, .pixels = &one }, .{ .x = 0, .width = 1 }, &key);
    try std.testing.expectEqual(rowKey(std.mem.sliceAsBytes(&one)), key[0]);
    var data: [10]value.Pixel = undefined;
    for (&data, 0..) |*p, i| p.* = .{ @intCast(i), 0, 0, 255 };
    var hashes: [2]u64 = undefined;
    keys(.{ .width = 5, .height = 2, .pixels = &data }, .{ .x = 2, .width = 3 }, &hashes);
    try std.testing.expectEqual(rowKey(std.mem.sliceAsBytes(data[7..])), hashes[1]);
    try std.testing.expect(hashes[0] != hashes[1]);
}

test "row keys separate every one-bit change and every length" {
    // Long enough to pass through the chunk, single-state and tail steps.
    // Flipped rows are compared with each other, not only with the row, so
    // two differences that cancel where they meet would show.
    const len = 2 * chunk_bytes + state_bytes + 4;
    var row: [len]u8 = undefined;
    for (&row, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    var seen: [len * 8 + 1 + len]u64 = undefined;
    seen[0] = rowKey(&row);
    for (0..len * 8) |bit| {
        row[@divFloor(bit, 8)] ^= @as(u8, 1) << @intCast(bit % 8);
        seen[1 + bit] = rowKey(&row);
        row[@divFloor(bit, 8)] ^= @as(u8, 1) << @intCast(bit % 8);
    }
    const zeros: [len]u8 = @splat(0);
    for (0..len) |prefix| seen[1 + len * 8 + prefix] = rowKey(zeros[0..prefix]);
    std.mem.sort(u64, &seen, {}, std.sort.asc(u64));
    for (seen[1..], seen[0 .. seen.len - 1]) |key, previous| try std.testing.expect(key != previous);
    var copy: [len + 1]u8 = undefined;
    @memcpy(copy[1..], &row);
    try std.testing.expectEqual(rowKey(&row), rowKey(copy[1..]));
}

test {
    std.testing.refAllDecls(@This());
}
