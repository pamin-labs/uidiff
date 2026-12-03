//! Refines provisional bands around compact elements and mixed shifts.

const std = @import("std");
const band = @import("band.zig");
const insertion = @import("insertion.zig");
const recolor = @import("recolor.zig");
const value = @import("../../value.zig");
const pixel = @import("../pixel.zig");
const Image = value.Image;

const PixelSamples = struct {
    appearance: usize = 0,
    positional: usize = 0,
    shifted: usize = 0,
};

/// The rows a band's samples read: `reference_y` in the image whose pixels are
/// sampled, `compared_y` in the image they are compared with, `shift` rows
/// apart for the shifted comparison.
const PixelBand = struct { reference_y: usize, compared_y: usize, height: usize, shift: usize };
/// What a band's samples compare: each pixel's color, or whether it shows ink
/// over the backdrop row.
const Sampling = union(enum) { color, silhouette: []const value.Pixel };

const color_sample_columns = 96;

const silhouette_sample_columns = 64;

const sample_rows = 64;

const min_sample_support = 16;

const min_silhouette_band_rows = 32;

const min_mixed_anchor_rows = 4;

/// Caps the rows of a two-sided replacement band.
pub const max_replacement_rows = 64;

/// Places a one-sided element at the best boundary among equivalent row matches.
pub fn refineElements(row_keys: *const band.KeyPair, bounds: band.Bounds, bands: []band.Band) void {
    const sample = bounds.sample;
    if (bands.len < 2) return;
    recoverGrowingEdits(sample.*, bounds.scroll_px, bands);
    refineMixedPaths(sample.*, bounds.scroll_px, bands);
    for (bands[0 .. bands.len - 1], bands[1..]) |*row_band, next| {
        if (row_band.mode != .regular or row_band.paired() != 0) continue;
        const side = row_band.surplusSide();
        const count = @max(row_band.removed, row_band.inserted);
        if (count <= 2 * bounds.scroll_px or next.paired() < @divFloor(count, 2)) continue;
        if (next.before != row_band.rows(.before).end() or next.after != row_band.rows(.after).end()) continue;
        const shorter = row_keys.get(side.other());
        const longer = row_keys.get(side);
        const image = sample.pair.get(side);
        const original = row_band.rows(side).y;
        const aligned = row_band.rows(side.other()).y;
        var distance: usize = 0;
        const max_distance = @min(aligned, original, count, insertion.max_panel_shift_rows);
        while (distance < max_distance) : (distance += 1) {
            const key = shorter[aligned - distance - 1];
            const y = original - distance - 1;
            if (key != longer[y] or key != longer[y + count]) break;
        }
        const best = compactElement(image, original - distance, original, count, sample.columns);
        row_band.before -= original - best;
        row_band.after -= original - best;
        row_band.mode = .element;
    }
}

// Growth fixes the net offset. A locally edited head of the moved list can
// be paired against the new row instead, because it lost its exact row hashes.
fn recoverGrowingEdits(sample: band.Sample, scroll_px: usize, bands: []band.Band) void {
    const growth = sample.pair.after.height -| sample.pair.before.height;
    if (growth <= scroll_px) return;
    for (bands[0 .. bands.len - 1], 0..) |*row_band, index| {
        const next = &bands[index + 1];
        const count = row_band.removed;
        if (count == 0 or count > growth or row_band.inserted != count + growth or row_band.mode != .regular) continue;
        if (next.before != row_band.rows(.before).end() or next.after != row_band.rows(.after).end() or
            next.removed != next.inserted or next.removed < growth) continue;
        if (!prefersGrowthOffset(sample, row_band.*, growth)) continue;
        next.* = .{ .before = row_band.before, .after = row_band.after + growth, .removed = next.removed + count, .inserted = next.inserted + count };
        row_band.removed = 0;
        row_band.inserted = growth;
    }
}

fn prefersGrowthOffset(sample: band.Sample, row_band: band.Band, growth: usize) bool {
    const totals = sampleBand(.color, sample.pair.before, sample.pair.after, sample.columns, .{
        .reference_y = row_band.before,
        .compared_y = row_band.after,
        .height = row_band.removed,
        .shift = growth,
    });
    return totals.positional >= min_sample_support and
        recolor.paintDensity(totals.shifted, totals.positional) != .gt;
}

// Equivalent repeated rows can match at several boundaries. Prefer the
// smallest enclosure that covers the changed content.
fn compactElement(image: Image, first: usize, last: usize, count: usize, sample_columns: value.ColumnRange) usize {
    if (first == last) return last;
    var best = last;
    var best_ink_first = image.height;
    var best_height = count + 1;
    var ink_first = first;
    var scan_end = first;
    var ink_end = first;
    for (first..last + 1) |y| {
        const candidate_end = y + count;
        while (scan_end < candidate_end) : (scan_end += 1) {
            if (!pixel.blankBand(image, scan_end, 1, sample_columns)) ink_end = scan_end + 1;
        }
        ink_first = @max(y, ink_first);
        while (ink_first < ink_end and pixel.blankBand(image, ink_first, 1, sample_columns)) : (ink_first += 1) {}
        if (ink_end <= ink_first) continue;
        const height = ink_end - ink_first;
        if (height < best_height or (height == best_height and ink_first <= best_ink_first)) {
            best = y;
            best_ink_first = ink_first;
            best_height = height;
        }
    }
    return best;
}

// An opposite one-sided gap can be the tail of a recolored element
// that lost its row anchors. Only repack it when the following match
// supports the final displacement and the foreground silhouette agrees.
fn refineMixedPaths(sample: band.Sample, scroll_px: usize, bands: []band.Band) void {
    if (bands.len < 3) return;
    for (0..bands.len - 2) |i| {
        const first = bands[i];
        const second = bands[i + 1];
        const next = bands[i + 2];
        if (first.mode != .regular or second.mode != .regular or first.paired() < min_mixed_anchor_rows) continue;
        if (second.before != next.before -| second.removed or second.after != next.after -| second.inserted) continue;
        if (next.paired() < min_mixed_anchor_rows) continue;
        const gap: band.Band = .{
            .before = first.before,
            .after = first.after,
            .removed = next.before - first.before,
            .inserted = next.after - first.after,
        };
        if (gap.surplusSide() == .after) {
            if (first.removed <= first.inserted or second.removed != 0) continue;
        } else if (first.inserted <= first.removed or second.inserted != 0) continue;
        if (!shapeKeepsShift(sample, scroll_px, gap)) continue;

        const paired = gap.paired();
        const removed = gap.removed - paired;
        const added = gap.inserted - paired;
        bands[i] = .{ .before = gap.before, .after = gap.after, .removed = removed, .inserted = added };
        bands[i + 1] = .{ .before = gap.before + removed, .after = gap.after + added, .removed = paired, .inserted = paired };
    }
}

// A recolored element can lose all of its row hashes. Prefer the shift
// that preserves its foreground silhouette when the surrounding hashes
// already establish a shift.
fn shapeKeepsShift(sample: band.Sample, scroll_px: usize, gap: band.Band) bool {
    if (@min(gap.before, gap.after) == 0) return false;
    const height = gap.paired();
    const shift = value.shift(gap.removed, gap.inserted);
    if (shift <= scroll_px or height < min_silhouette_band_rows) return false;
    const taller_side = gap.surplusSide();
    const shorter = sample.pair.get(taller_side.other());
    const taller = sample.pair.get(taller_side);
    const shorter_y = gap.rows(taller_side.other()).y;
    const taller_y = gap.rows(taller_side).y;
    const backdrop = shorter.rowRun(shorter_y - 1, sample.columns);
    const opposite = taller.rowRun(taller_y - 1, sample.columns);
    if (!pixel.sameRun(backdrop, opposite)) return false;

    const totals = sampleBand(.{ .silhouette = backdrop }, shorter, taller, sample.columns, .{
        .reference_y = shorter_y,
        .compared_y = taller_y,
        .height = height,
        .shift = shift,
    });
    return totals.appearance >= min_sample_support and totals.positional >= min_sample_support and totals.shifted == 0;
}

// Callers pass either side as the reference: the real before and after, or
// the shorter and taller image.
fn sampleBand(sampling: Sampling, reference: Image, compared: Image, sample_columns: value.ColumnRange, pixel_band: PixelBand) PixelSamples {
    const columns_target: usize = switch (sampling) {
        .color => color_sample_columns,
        .silhouette => silhouette_sample_columns,
    };
    const x_step = @max(1, @divFloor(sample_columns.width, columns_target));
    const y_step = @max(1, @divFloor(pixel_band.height, sample_rows));
    var totals: PixelSamples = .{};
    var y: usize = 0;
    while (y < pixel_band.height) : (y += y_step) {
        const reference_row = reference.rowRun(pixel_band.reference_y + y, sample_columns);
        const same = compared.rowRun(pixel_band.compared_y + y, sample_columns);
        const moved = compared.rowRun(pixel_band.compared_y + pixel_band.shift + y, sample_columns);
        var x: usize = 0;
        while (x < sample_columns.width) : (x += x_step) {
            switch (sampling) {
                .color => {
                    totals.positional += @intFromBool(!value.samePixel(reference_row[x], same[x]));
                    totals.shifted += @intFromBool(!value.samePixel(reference_row[x], moved[x]));
                },
                .silhouette => |backdrop| {
                    const ink = !value.samePixel(reference_row[x], backdrop[x]);
                    totals.appearance += @intFromBool(ink);
                    totals.positional += @intFromBool(ink != !value.samePixel(same[x], backdrop[x]));
                    totals.shifted += @intFromBool(ink != !value.samePixel(moved[x], backdrop[x]));
                },
            }
        }
    }
    return totals;
}

test "growth pairs an edited row head with its displaced body" {
    const row_key = @import("row_key.zig");
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(200, 180);
    defer before.deinit();
    var after = try canvas.Canvas.init(200, 220);
    defer after.deinit();
    before.fill(10, 70, 22, 29, .{ 95, 125, 180, 255 });
    before.fill(100, 74, 16, 12, canvas.inkShade(45, 4));
    before.fill(30, 128, 28, 24, .{ 180, 65, 114, 255 });
    after.copyRows(0, before, 0, 70);
    after.copyRows(110, before, 70, before.view.height);
    after.fill(48, 72, 105, 29, .{ 210, 120, 90, 255 });
    after.fill(100, 114, 16, 12, canvas.inkShade(115, 4));
    var before_keys: [180]u64 = undefined;
    var after_keys: [220]u64 = undefined;
    row_key.keys(before.view, .{ .x = 0, .width = 200 }, &before_keys);
    row_key.keys(after.view, .{ .x = 0, .width = 200 }, &after_keys);
    var bands = [_]band.Band{
        .{ .before = 0, .after = 0, .removed = 70, .inserted = 70 },
        .{ .before = 70, .after = 70, .removed = 32, .inserted = 72 },
        .{ .before = 102, .after = 142, .removed = 78, .inserted = 78 },
    };
    refineElements(&.{ .before = &before_keys, .after = &after_keys }, .{ .scroll_px = 2, .replacement_rows = 24, .sample = &.{ .pair = .{ .before = before.view, .after = after.view }, .columns = .{ .x = 0, .width = 200 } } }, &bands);
    try std.testing.expectEqual(@as(usize, 0), bands[1].removed);
    try std.testing.expectEqual(@as(usize, 40), bands[1].inserted);
    try std.testing.expectEqual(@as(usize, 110), bands[2].after);
}

test "an inserted row precedes the moved recolor in an ambiguous alignment" {
    const row_key = @import("row_key.zig");
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(120, 160);
    defer before.deinit();
    var after = try canvas.Canvas.init(120, 160);
    defer after.deinit();
    before.fill(30, 24, 70, 56, .{ 180, 180, 184, 255 });
    after.fill(40, 24, 50, 10, .{ 112, 141, 168, 255 });
    after.fill(30, 44, 70, 56, .{ 64, 124, 202, 255 });
    before.line(26, 112, 91, 4, 35);
    after.copyRows(110, before, 90, 130);
    var before_keys: [160]u64 = undefined;
    var after_keys: [160]u64 = undefined;
    row_key.keys(before.view, .{ .x = 0, .width = 120 }, &before_keys);
    row_key.keys(after.view, .{ .x = 0, .width = 120 }, &after_keys);
    // The recolor changes its row hashes. The initial alignment consumes
    // part of its old silhouette as a positional edit, then catches up.
    var bands = [_]band.Band{
        .{ .before = 20, .after = 20, .removed = 62, .inserted = 16 },
        .{ .before = 90, .after = 40, .removed = 0, .inserted = 70 },
        .{ .before = 90, .after = 110, .removed = 12, .inserted = 12 },
    };
    refineElements(&.{ .before = &before_keys, .after = &after_keys }, .{
        .scroll_px = 4,
        .replacement_rows = 48,
        .sample = &.{ .pair = .{ .before = before.view, .after = after.view }, .columns = .{ .x = 0, .width = 120 } },
    }, &bands);
    try std.testing.expectEqual(@as(usize, 0), bands[0].removed);
    try std.testing.expectEqual(@as(usize, 20), bands[0].inserted);
    try std.testing.expectEqual(@as(usize, 20), bands[1].before);
    try std.testing.expectEqual(@as(usize, 40), bands[1].after);
    try std.testing.expectEqual(@as(usize, 70), bands[1].removed);
    try std.testing.expectEqual(@as(usize, 70), bands[1].inserted);
}

test {
    std.testing.refAllDecls(@This());
}
