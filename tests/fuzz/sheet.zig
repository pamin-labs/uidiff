//! Fuzzes label layout and sheet rendering with arbitrary regions and
//! revealed content, then the PNG round trip of the sheet; and that a flawed
//! region, move or revealed box, or scale, is refused by both the sheet and
//! the report before either writes a byte.
const std = @import("std");
const uidiff = @import("uidiff");
const fuzz = @import("uidiff_testing").fuzz;
const testing = std.testing;
const Region = uidiff.Region;
const Move = uidiff.Move;

/// What makes the fuzzed input invalid, if anything.
const Flaw = enum { none, fractional, outside, empty, still_move, empty_revealed, invalid_scale };

const max_fuzz_regions = 2;

/// Scales no comparison accepts.
const invalid_factors = [_]f64{ 0, -1, -std.math.inf(f64), std.math.inf(f64), std.math.nan(f64) };

/// Valid scales are drawn in steps of 1/scale_steps up to max_scale_steps of them.
const scale_steps = 8;
const max_scale_steps = 40;

fn fuzzSheet(_: void, smith: *testing.Smith) !void {
    var before_pixels: fuzz.Storage = undefined;
    var after_pixels: fuzz.Storage = undefined;
    const before = fuzz.image(smith, &before_pixels);
    const after = fuzz.image(smith, &after_pixels);
    const pair: uidiff.Pair = .{ .before = before, .after = after };
    var storage: [max_fuzz_regions]Region = undefined;
    var regions: []Region = storage[0..smith.valueRangeAtMost(u8, 0, max_fuzz_regions)];
    for (regions, 1..) |*region, number| {
        const sides = smith.valueRangeAtMost(u8, 1, 3);
        region.* = .{
            .number = number,
            .before = if (sides & 1 != 0) box(smith, before.size()) else null,
            .after = if (sides & 2 != 0) box(smith, after.size()) else null,
        };
    }
    var shown: [1]uidiff.Revealed = undefined;
    var revealed: []uidiff.Revealed = shown[0..smith.valueRangeAtMost(u8, 0, shown.len)];
    for (revealed) |*content| content.* = .{ .after = box(smith, after.size()).wholePixels() };
    const flaw = smith.value(Flaw);
    var moves: []const Move = &.{};
    const canvas = pair.canvas();
    var scale: uidiff.Scale = .{ .factor = @as(f64, @floatFromInt(smith.valueRangeAtMost(u8, 1, max_scale_steps))) / scale_steps };
    switch (flaw) {
        .none => {},
        .invalid_scale => scale = .{ .factor = invalid_factors[smith.valueRangeLessThan(u8, 0, invalid_factors.len)] },
        .fractional, .outside, .empty => {
            // The report checks against the canvas, so a box outside it is
            // outside its image for both writers.
            var flawed = box(smith, after.size());
            switch (flaw) {
                .fractional => flawed.x += 0.5,
                .outside => flawed.x = @floatFromInt(canvas.width),
                .empty => flawed.width = 0,
                .none, .still_move, .empty_revealed, .invalid_scale => unreachable,
            }
            storage[0] = .{ .number = 1, .after = flawed };
            regions = storage[0..@max(regions.len, 1)];
        },
        .still_move => moves = &.{.{ .before = .{ .y = 0, .height = 1 }, .after = .{ .y = 0, .height = 1 }, .columns = .{ .x = 0, .width = 1 } }},
        .empty_revealed => {
            shown[0] = .{ .after = .{ .x = 0, .y = 0, .width = 0, .height = 1 } };
            revealed = shown[0..1];
        },
    }
    var encoded: std.Io.Writer.Allocating = .init(testing.allocator);
    defer encoded.deinit();
    const findings: uidiff.Findings = .{ .regions = regions, .moves = moves, .revealed = revealed, .scale = scale };
    const sheet = uidiff.encodeSheet(testing.io, testing.allocator, pair, findings, &encoded.writer);
    var report: std.Io.Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const written = uidiff.report.write(findings, canvas, &report.writer);
    if (flaw != .none) {
        const expected: uidiff.Findings.CheckError = switch (flaw) {
            .still_move => error.InvalidMove,
            .empty_revealed => error.InvalidRevealed,
            .fractional, .outside, .empty => error.InvalidRegionBox,
            .invalid_scale => error.InvalidScale,
            .none => unreachable,
        };
        try testing.expectError(expected, sheet);
        try testing.expectError(expected, written);
        try testing.expectEqual(@as(usize, 0), encoded.written().len);
        try testing.expectEqual(@as(usize, 0), report.written().len);
        return;
    }
    try sheet;
    try written;
    var decoded = try uidiff.decode(testing.allocator, encoded.written(), uidiff.max_decode_bytes);
    defer decoded.deinit();
    try testing.expect(decoded.image.valid());
}

/// A whole-pixel box inside the image, the only boxes Region.check accepts.
fn box(smith: *testing.Smith, size: uidiff.Size) uidiff.Box {
    const x = smith.valueRangeAtMost(u16, 0, @intCast(size.width - 1));
    const y = smith.valueRangeAtMost(u16, 0, @intCast(size.height - 1));
    const width = smith.valueRangeAtMost(u16, 1, @intCast(size.width - x));
    const height = smith.valueRangeAtMost(u16, 1, @intCast(size.height - y));
    return .fromPixels(x, y, width, height);
}

test "fuzz annotated sheets, their PNG round trip and refused flaws" {
    try testing.fuzz({}, fuzzSheet, .{});
}

test {
    std.testing.refAllDecls(@This());
}
