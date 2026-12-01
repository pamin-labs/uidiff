//! Recognizes stationary header and footer chrome and intervening spacing.

const std = @import("std");
const band = @import("band.zig");
const anchors = @import("anchors.zig");
const value = @import("../../value.zig");
const cards = @import("../cards.zig");
const columns = @import("../columns.zig");
const Image = value.Image;

// Footer chrome must begin within the last quarter of the image.
const footer_zone_divisor = 4;
// A fixed header's leading scroll must begin within the first quarter.
const header_zone_divisor = 4;

// A footer edge should cross at least half the image.
const footer_edge_divisor = 2;

// An inset paint stripe that returns to the body within this many rows
// can be an item after a deletion, even close to the bottom of the image.
const max_inset_stripe_rows = 32;

/// Reports whether row y of an image height rows tall lies where footer chrome may begin.
pub fn inFooterZone(y: usize, height: usize) bool {
    return y >= height - height / footer_zone_divisor;
}

/// Reports whether row y of an image height rows tall lies where a fixed header's
/// leading scroll may begin.
pub fn inHeaderZone(y: usize, height: usize) bool {
    return y < height / header_zone_divisor;
}

/// Finds the first stationary footer anchor, or the end of the anchor list.
pub fn footerStart(content_matches: []const band.Match, before: band.Keys, after: band.Keys, before_background: ?u64, after_background: ?u64, bounds: band.Bounds) usize {
    const last = for (0..content_matches.len) |i| {
        const index = content_matches.len - 1 - i;
        if (content_matches[index].displacement() == 0) break index;
    } else return content_matches.len;
    if (!stationaryFooter(before, after, content_matches[last].before, before_background, after_background, bounds.scroll_px)) return content_matches.len;

    var first = last;
    var next = last;
    while (next > 0) {
        next -= 1;
        const anchor = content_matches[next];
        if (anchor.displacement() != 0) continue;
        const start = anchor.before + anchor.height;
        const end = content_matches[first].before;
        if (!joinsFooter(bounds, end - start)) break;
        first = next;
    }
    // A return to offset zero can be a deletion in the body. Require
    // separate viewport chrome at the boundary before clipping any rows.
    const sample = bounds.sample;
    const start = content_matches[first].before;
    if (first == 0 or !inFooterZone(start, before.len)) return content_matches.len;
    const image = sample.pair.before;
    // Chrome begins at a shared horizontal edge. Compare the paint on
    // either side of that edge instead of assuming a single backdrop.
    const shared_width = @min(image.width, sample.pair.after.width);
    var edge: usize = 0;
    for (image.row(start - 1)[0..shared_width], image.row(start)[0..shared_width], sample.pair.after.row(start - 1)[0..shared_width], sample.pair.after.row(start)[0..shared_width]) |old_above, old_below, new_above, new_below| {
        edge += @intFromBool(!value.samePixel(old_above, old_below) and !value.samePixel(new_above, new_below));
    }
    if (sample.columns.width != 0 and cards.closesPanel(image, sample.columns, start)) return first;
    if (insetStripe(before, before_background, image, start)) return content_matches.len;
    if (footer_edge_divisor * edge >= shared_width) return first;
    // Clipping can put paint from the moving pane immediately above the
    // fixed edge on one side. Compare the footer with the body's backdrop.
    const background_y = std.mem.indexOfScalar(u64, before, before_background orelse return content_matches.len) orelse return content_matches.len;
    var changed: usize = 0;
    for (image.row(start), image.row(background_y)) |chrome, body| {
        changed += @intFromBool(!value.samePixel(chrome, body));
    }
    return if (changed >= image.width / footer_edge_divisor) first else content_matches.len;
}

/// Reports whether a stationary run this many rows tall, directly above
/// footer chrome, can belong to that chrome rather than to the body.
pub fn joinsFooter(bounds: band.Bounds, rows: usize) bool {
    return rows <= bounds.replacement_px;
}

/// Reports whether a short run contains visible foreground paint.
pub fn hasVisibleStripe(row_keys: band.Keys, background_key: ?u64, bounds: band.Bounds, start: usize, count: usize) bool {
    const image = bounds.sample.pair.before;
    const background_row = background_key orelse return false;
    for (row_keys[start..][0..count], start..) |key, y| {
        if (key != background_row) return insetStripe(row_keys, background_row, image, y);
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
        const paired = @min(row_band.removed, row_band.inserted);
        const rows = onSide(row_band, side);
        if (rows.height > paired and !std.mem.allEqual(u64, row_keys[rows.y + paired .. rows.y + rows.height], key)) {
            content = true;
            break;
        }
    }
    if (!content) return;
    const background_y = std.mem.indexOfScalar(u64, row_keys, key) orelse return;
    for (bands) |*row_band| {
        const rows = onSide(row_band.*, side);
        const other = onSide(row_band.*, side.other()).height;
        if (other == 0 and rows.height != 0 and std.mem.allEqual(u64, row_keys[rows.y .. rows.y + rows.height], key)) row_band.mode = .{ .spacing = background_y };
    }
}

/// Checks whether the leading clipped rows are fixed header paint.
pub fn fixedHeaderPadding(bounds: band.Bounds, start: usize, end: usize) bool {
    const sample = bounds.sample;
    if (sample.columns.width < 2 or start == 0 or !columns.blankBand(sample.pair.before, start, end - start, sample.columns)) return false;
    const left = sample.columns.x;
    const right = left + sample.columns.width - 1;
    const header = sample.pair.before.row(start - 1);
    const before_row = sample.pair.before.row(start);
    const after_row = sample.pair.after.row(start);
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

// A band's first row and row count on one side.
fn onSide(row_band: band.Band, side: value.Side) value.RowRange {
    return switch (side) {
        .before => .{ .y = row_band.before, .height = row_band.removed },
        .after => .{ .y = row_band.after, .height = row_band.inserted },
    };
}

fn insetStripe(row_keys: band.Keys, background_key: ?u64, image: Image, start: usize) bool {
    const background_y = std.mem.indexOfScalar(u64, row_keys, background_key orelse return false) orelse return false;
    const body = image.row(background_y);
    const stripe = image.row(start);
    if (!value.samePixel(stripe[0], body[0]) or !value.samePixel(stripe[image.width - 1], body[image.width - 1])) return false;
    const end = @min(row_keys.len, start + max_inset_stripe_rows + 1);
    for (row_keys[start + 1 .. end]) |key| {
        if (key != row_keys[start]) return key == background_key.?;
    }
    return false;
}

fn stationaryFooter(before: band.Keys, after: band.Keys, start: usize, before_background: ?u64, after_background: ?u64, limit: usize) bool {
    if (std.mem.eql(u64, before[start..], after[start..])) return true;
    // A button or label can change inside an otherwise fixed footer.
    // Require a stationary run of content beyond its last changed row.
    var matched: usize = 0;
    var y = before.len;
    while (y > start) {
        y -= 1;
        if (before[y] != after[y]) break;
        if (anchors.isContent(before[y], before_background, after_background)) matched += 1;
    }
    return matched > 2 * limit;
}

test {
    std.testing.refAllDecls(@This());
}
