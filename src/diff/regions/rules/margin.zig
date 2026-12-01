//! Recovers distinct color edits embedded in dimmed margins.

const std = @import("std");
const candidate = @import("../candidate.zig");
const bounds = @import("bounds.zig");
const collector = @import("../collector.zig");
const Pass = @import("pass.zig").Pass;
const scrim = @import("scrim.zig");
const value = @import("../../../value.zig");
const Box = value.Box;
const Region = value.Region;
const Image = value.Image;

/// The edge of an area a margin is read from.
const MarginEdge = enum { top, bottom };

const shade_margin_width = value.CssPx.init(64);

const shade_margin_height = value.CssPx.init(12);

const shade_mark_width_divisor = 4;

const shade_support_divisor = 2;

// A small drift in shadow transmission is insufficient to separate an edit.
const shade_mark_residual: f32 = 6;

/// Adds a separate color edit embedded in the flat dimmed margin of the one
/// candidate. Applies to exactly one candidate when no move is retained and
/// storage has room for a second. The enclosing region remains available to
/// account for the rest of the changed pixels. Asserts count is within storage.
pub fn apply(pass: *Pass, storage: []candidate.Candidate, count: usize) usize {
    std.debug.assert(count <= storage.len);
    if (count != 1 or pass.moves.len != 0 or storage.len <= 1) return count;
    // This smaller edit has independent evidence inside the shaded extent.
    // It must bypass the normal nearby-box merger.
    storage[1] = shadeMarginEdit(storage[0].region, pass.pair, pass.scale) orelse return count;
    return 2;
}

fn shadeMarginEdit(region: Region, pair: value.Pair, scale: value.Scale) ?candidate.Candidate {
    if (pair.before.width != pair.after.width or pair.before.height != pair.after.height) return null;
    const box = candidate.stationaryBox(region) orelse return null;
    const viewport = Box.fromPixels(0, 0, pair.before.width, pair.before.height);
    if (std.meta.eql(box, viewport) or box.width < scale.toDevice(shade_margin_width)) return null;
    const area = box.wholePixels();
    const extent = bounds.deviceIndex(@min(scale.toDevice(shade_margin_height), box.height / 2));
    return shadeMargin(pair, area, extent, .top) orelse shadeMargin(pair, area, extent, .bottom);
}

fn shadeMargin(pair: value.Pair, area: value.PixelRect, extent: usize, edge: MarginEdge) ?candidate.Candidate {
    const width = area.width;
    const area_right = area.right();
    const area_bottom = area.bottom();
    const center = area.x + width / 2;
    const max_mark_width = width / shade_mark_width_divisor;
    const min_support = width / shade_support_divisor;
    var mark: value.PixelBounds = .empty;
    var evidence: usize = 0;
    var strongest: f32 = 0;
    // A margin must reach a stronger change. A page-wide tint alone does
    // not provide evidence that a smaller mark is independent.
    for (0..extent) |row| {
        const y = if (edge == .top) area.y + row else area_bottom - 1 - row;
        const before_row = pair.before.row(y);
        const after_row = pair.after.row(y);
        const source = scrim.tone(before_row[center]);
        const brightness = @reduce(.Add, source);
        if (brightness == 0) break;
        const transmission = @reduce(.Add, scrim.tone(after_row[center])) / brightness;
        const shade: scrim.Scrim = .{ .transmission = transmission, .base = @splat(0) };
        if (transmission < scrim.min_shadow_transmission or transmission >= 1 or !shade.matches(before_row[center], after_row[center])) break;
        var support: usize = 0;
        var line_left = area_right;
        var line_right = area.x;
        var count: usize = 0;
        for (area.x..area_right) |x| {
            if (value.samePixel(before_row[x], after_row[x])) continue;
            if (shade.matches(before_row[x], after_row[x])) {
                support += 1;
            } else {
                line_left = @min(line_left, x);
                line_right = x + 1;
                count += 1;
                strongest = @max(strongest, shade.residual(before_row[x], after_row[x]));
            }
        }
        if (support < min_support or line_right -| line_left > max_mark_width) break;
        if (line_right > line_left) {
            mark.includeRun(line_left, line_right, y);
            evidence += count;
            if (mark.right - mark.x > max_mark_width) return null;
        }
    } else return null;
    if (evidence < collector.min_region_pixels or strongest < shade_mark_residual) return null;
    // Evidence comes only from included runs, so the mark is not empty.
    const found = mark.rect().?;
    const box = Box.fromPixels(found.x, found.y, found.width, found.height);
    return .{ .region = .{ .before = box, .after = box }, .pixels = evidence };
}

test "faint shadow variation at the margin is not a separate color edit" {
    const width = 96;
    const height = 24;
    const base: value.Pixel = .{ 22, 25, 33, 255 };
    const shade: value.Pixel = .{ 19, 21, 28, 255 };
    const near_corner: value.Pixel = .{ 22, 24, 32, 255 };
    const fill: value.Pixel = .{ 45, 50, 62, 255 };
    const canvas = @import("uidiff_test_canvas").Painters(Image);
    const before_page = try canvas.Canvas.init(width, height);
    defer before_page.deinit();
    before_page.fill(0, 0, width, height, base);
    const after_page = try canvas.Canvas.init(width, height);
    defer after_page.deinit();
    after_page.fill(0, 0, width, height, shade);
    after_page.fill(0, 4, width, 16, fill);
    after_page.fill(0, 0, 8, 4, near_corner);
    const before = before_page.view;
    const after = after_page.view;
    const area: value.PixelRect = .{ .x = 0, .y = 0, .width = width, .height = height };
    try std.testing.expectEqual(null, shadeMargin(.{ .before = before, .after = after }, area, 8, .top));
}

test {
    std.testing.refAllDecls(@This());
}
