//! Recognizes stationary header and footer chrome and intervening spacing.

const std = @import("std");
const band = @import("band.zig");
const anchors = @import("anchors.zig");
const value = @import("../../value.zig");
const cards = @import("../cards.zig");
const pixel = @import("../pixel.zig");
const Image = value.Image;

// Footer chrome must begin within the last quarter of the image.
const footer_zone_divisor = 4;
// A fixed header's leading scroll must begin within the first quarter.
const header_zone_divisor = 4;

// A footer edge should cross at least half the image; `crossesHalf` is the
// one test that applies it.
const footer_edge_divisor = 2;

// An inset paint stripe that returns to the body within this many rows
// can be an item after a deletion, even close to the bottom of the image.
const max_inset_stripe_rows = 32;

/// Reports whether row y of an image height rows tall lies where footer chrome may begin.
pub fn inFooterZone(y: usize, height: usize) bool {
    return y >= height - @divFloor(height, footer_zone_divisor);
}

/// Reports whether row y of an image height rows tall lies where a fixed header's
/// leading scroll may begin.
pub fn inHeaderZone(y: usize, height: usize) bool {
    return y < @divFloor(height, header_zone_divisor);
}

/// Finds the first stationary footer anchor, or the end of the anchor list.
pub fn footerStart(content_matches: []const band.Match, before: band.Keys, after: band.Keys, backgrounds: *const anchors.Backgrounds, bounds: band.Bounds) usize {
    const last = for (0..content_matches.len) |i| {
        const index = content_matches.len - 1 - i;
        if (content_matches[index].displacement() == 0) break index;
    } else return content_matches.len;
    if (!stationaryFooter(before, after, content_matches[last].before, backgrounds, bounds.scroll_px)) return content_matches.len;

    var first = last;
    var next = last;
    while (next > 0) {
        next -= 1;
        const anchor = content_matches[next];
        if (anchor.displacement() != 0) continue;
        const gap_first = anchor.before + anchor.height;
        const gap_end = content_matches[first].before;
        if (!joinsFooter(bounds, gap_end - gap_first)) break;
        first = next;
    }
    // A return to offset zero can be a deletion in the body. Require
    // separate viewport chrome at the boundary before clipping any rows.
    const sample = bounds.sample;
    const footer_y = content_matches[first].before;
    if (first == 0 or !inFooterZone(footer_y, before.len)) return content_matches.len;
    const image = sample.pair.before;
    // Chrome begins at a shared horizontal edge. Compare the paint on
    // either side of that edge instead of assuming a single backdrop.
    const shared = pixel.commonColumns(sample.pair);
    var edge: usize = 0;
    for (image.rowRun(footer_y - 1, shared), image.rowRun(footer_y, shared), sample.pair.after.rowRun(footer_y - 1, shared), sample.pair.after.rowRun(footer_y, shared)) |old_above, old_below, new_above, new_below| {
        edge += @intFromBool(!value.samePixel(old_above, old_below) and !value.samePixel(new_above, new_below));
    }
    if (sample.columns.width != 0 and cards.closesPanel(image, sample.columns, footer_y)) return first;
    if (insetStripe(before, backgrounds.before, image, footer_y)) return content_matches.len;
    if (crossesHalf(edge, shared.width)) return first;
    // Clipping can put paint from the moving pane immediately above the
    // fixed edge on one side. Compare the footer with the body's backdrop.
    const background_y = std.mem.indexOfScalar(u64, before, backgrounds.before orelse return content_matches.len) orelse return content_matches.len;
    var changed: usize = 0;
    for (image.row(footer_y), image.row(background_y)) |chrome, body| {
        changed += @intFromBool(!value.samePixel(chrome, body));
    }
    return if (crossesHalf(changed, image.width)) first else content_matches.len;
}

/// Reports whether a stationary run this many rows tall, directly above
/// footer chrome, can belong to that chrome rather than to the body.
pub fn joinsFooter(bounds: band.Bounds, height: usize) bool {
    return height <= bounds.replacement_rows;
}

/// Reports whether a short run contains visible foreground paint.
pub fn hasVisibleStripe(row_keys: band.Keys, background_key: ?u64, bounds: band.Bounds, y: usize, height: usize) bool {
    const image = bounds.sample.pair.before;
    const background_row = background_key orelse return false;
    for (row_keys[y..][0..height], y..) |key, row_y| {
        if (key != background_row) return insetStripe(row_keys, background_row, image, row_y);
    }
    return false;
}

/// Tags the unmatched bands that consist of a full spacing run on `side`,
/// naming a background row by its key; the comparison confirms the run by
/// its bytes.
pub fn tagSpacing(bands: []band.Band, row_keys: band.Keys, background_key: ?u64, side: value.Side) void {
    const key = background_key orelse return;
    var content = false;
    for (bands) |row_band| {
        const paired = row_band.paired();
        const rows = row_band.rows(side);
        if (rows.height > paired and !std.mem.allEqual(u64, row_keys[rows.y + paired .. rows.end()], key)) {
            content = true;
            break;
        }
    }
    if (!content) return;
    const background_y = std.mem.indexOfScalar(u64, row_keys, key) orelse return;
    for (bands) |*row_band| {
        const rows = row_band.rows(side);
        const other = row_band.rows(side.other()).height;
        if (other == 0 and rows.height != 0 and std.mem.allEqual(u64, row_keys[rows.y..rows.end()], key)) row_band.mode = .{ .spacing = background_y };
    }
}

/// Checks whether the leading clipped rows are fixed header paint.
pub fn fixedHeaderPadding(bounds: band.Bounds, first: usize, end: usize) bool {
    const sample = bounds.sample;
    if (sample.columns.width < 2 or first == 0 or !pixel.blankBand(sample.pair.before, first, end - first, sample.columns)) return false;
    const left = sample.columns.x;
    const right = sample.columns.end() - 1;
    const header = sample.pair.before.row(first - 1);
    const before_row = sample.pair.before.row(first);
    const after_row = sample.pair.after.row(first);
    if (value.samePixel(header[left], before_row[left]) or value.samePixel(header[right], before_row[right])) return false;
    // The stationary header and the unclipped paint meet at the same
    // position on both sides of the moving content.
    return value.samePixel(before_row[left], after_row[left]) and value.samePixel(before_row[right], after_row[right]);
}

/// Reports whether a scroll offset persists through the remaining anchors.
pub fn scrollPersists(remaining: []const band.Match, first: usize) bool {
    if (first >= remaining.len) return false;
    const shift = remaining[first].displacement();
    for (remaining[first + 1 ..]) |anchor| {
        const displacement = anchor.displacement();
        if (if (shift > 0) displacement < shift else displacement > shift) return false;
    }
    return true;
}

/// Reports whether `count` columns are at least half of `width`, that is, at
/// least ⌈width / 2⌉ columns.
fn crossesHalf(count: usize, width: usize) bool {
    return footer_edge_divisor * count >= width;
}

fn insetStripe(row_keys: band.Keys, background_key: ?u64, image: Image, y: usize) bool {
    const background_y = std.mem.indexOfScalar(u64, row_keys, background_key orelse return false) orelse return false;
    const body = image.row(background_y);
    const stripe = image.row(y);
    if (!value.samePixel(stripe[0], body[0]) or !value.samePixel(stripe[image.width - 1], body[image.width - 1])) return false;
    const end = @min(row_keys.len, y + max_inset_stripe_rows + 1);
    for (row_keys[y + 1 .. end]) |key| {
        if (key != row_keys[y]) return key == background_key.?;
    }
    return false;
}

fn stationaryFooter(before: band.Keys, after: band.Keys, first: usize, backgrounds: *const anchors.Backgrounds, scroll_px: usize) bool {
    if (std.mem.eql(u64, before[first..], after[first..])) return true;
    // A button or label can change inside an otherwise fixed footer.
    // Require a stationary run of content beyond its last changed row.
    var matched: usize = 0;
    var y = before.len;
    while (y > first) {
        y -= 1;
        if (before[y] != after[y]) break;
        if (backgrounds.isContent(before[y])) matched += 1;
    }
    return matched > 2 * scroll_px;
}

test "a footer on an odd width differs from the body across more than half the row" {
    // Width 5: two differing columns are fewer than half, three are not.
    // The row above the footer shares its first column, so the edge crosses
    // too few columns in both cases and the body backdrop decides. Row 0 is
    // the body row because its key is the first one equal to the before
    // background key.
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const keys = [_]u64{ 1, 1, 1, 1, 1, 1, 2, 2 };
    const backgrounds: anchors.Backgrounds = .{ .before = 1, .after = 1 };
    const matches = [_]band.Match{ .{ .before = 0, .after = 0, .height = 2 }, .{ .before = 6, .after = 6, .height = 2 } };
    for ([_]struct { changed: usize, footer: usize }{ .{ .changed = 2, .footer = matches.len }, .{ .changed = 3, .footer = 1 } }) |case| {
        var page = try canvas.Canvas.init(5, keys.len);
        defer page.deinit();
        page.fill(0, 5, 1, 1, .{ 0, 0, 0, 255 });
        page.fill(0, 6, case.changed, 2, .{ 0, 0, 0, 255 });
        const sample: band.Sample = .{ .pair = .{ .before = page.view, .after = page.view }, .columns = .{ .x = 0, .width = 0 } };
        const bounds: band.Bounds = .{ .scroll_px = 1, .replacement_rows = 2, .sample = &sample };
        try std.testing.expectEqual(case.footer, footerStart(&matches, &keys, &keys, &backgrounds, bounds));
    }
}

test {
    std.testing.refAllDecls(@This());
}
