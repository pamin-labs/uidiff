//! Hashes and aligns rows into bands for scrolling and resizing.

const std = @import("std");

const band = @import("rows/band.zig");
const row_key = @import("rows/row_key.zig");
const search = @import("rows/search.zig");
const anchors = @import("rows/anchors.zig");
const assembly = @import("rows/assembly.zig");
const chrome = @import("rows/chrome.zig");
const insertion = @import("rows/insertion.zig");
const recolor = @import("rows/recolor.zig");
const refinement = @import("rows/refinement.zig");
const pixel = @import("pixel.zig");
const value = @import("../value.zig");
const Scope = @import("scope.zig").Scope;
const Image = value.Image;
const Allocator = std.mem.Allocator;

/// A pair of row ranges, with any surplus treated as one-sided.
pub const Band = band.Band;
/// Bands from row alignment, and the row keys they pair rows by.
pub const Aligned = band.Aligned;
/// Gives the rows between two bands that alignment pairs in order.
pub const gapBefore = band.gapBefore;
/// Gives the rows of a gap that sit at the same index on both sides.
pub const stationaryGap = band.stationaryGap;
/// Hashes each image row across a column range.
pub const keys = row_key.keys;

/// Reuses the frontier, row matches, and frequency map across column alignments.
pub const Workspace = struct {
    raw: []band.Match = &.{},
    content: []band.Match = &.{},
    frontier: []search.Diagonal = &.{},
    frequencies: std.AutoHashMapUnmanaged(u64, usize) = .empty,

    /// Releases all retained alignment buffers.
    pub fn deinit(self: *Workspace, allocator: Allocator) void {
        value.freeUnfilled(band.Match, allocator, self.raw);
        value.freeUnfilled(band.Match, allocator, self.content);
        value.freeUnfilled(search.Diagonal, allocator, self.frontier);
        self.frequencies.deinit(allocator);
        self.* = undefined;
    }
};

/// Hashes the scope's span in each image row into before_keys and after_keys,
/// then aligns them under the scope's limits: the bands, or null for
/// positional comparison. The result borrows bands and the keys. Asserts each
/// key slice holds one key per row of its image.
pub fn alignScope(allocator: Allocator, scope: Scope, before_keys: []u64, after_keys: []u64, bands: []band.Band, filtered: []u64, workspace: *Workspace) Allocator.Error!?band.Aligned {
    std.debug.assert(before_keys.len == scope.pair.before.height);
    std.debug.assert(after_keys.len == scope.pair.after.height);
    keys(scope.pair.before, scope.span, before_keys);
    keys(scope.pair.after, scope.span, after_keys);
    return alignKeys(allocator, scope, .{ .before = before_keys, .after = after_keys }, bands, filtered, workspace);
}

/// Aligns the scope's rows by keys already hashed from its span, or returns
/// null for positional comparison. The result borrows bands and the keys.
/// Asserts the span is not empty, each key slice holds one key per row of its
/// image, and bands and filtered fit every row of both.
pub fn alignKeys(allocator: Allocator, scope: Scope, row_keys: band.KeyPair, bands: []band.Band, filtered: []u64, workspace: *Workspace) Allocator.Error!?band.Aligned {
    const before_keys = row_keys.before;
    const after_keys = row_keys.after;
    std.debug.assert(scope.span.width != 0);
    std.debug.assert(before_keys.len == scope.pair.before.height);
    std.debug.assert(after_keys.len == scope.pair.after.height);
    std.debug.assert(bands.len > before_keys.len + after_keys.len);
    std.debug.assert(filtered.len >= before_keys.len + after_keys.len);
    if (scope.part == .group and (std.mem.allEqual(u64, before_keys, before_keys[0]) or
        std.mem.allEqual(u64, after_keys, after_keys[0]))) return null;
    // A compact change is local motion, even if re-pairing its two edges
    // happens to match a few rows at a different offset.
    const narrow_view = (scope.part == .group or before_keys.len == after_keys.len) and scope.span.width <= scope.limits.local_px;
    const growing_column = scope.part == .group and before_keys.len != after_keys.len;
    if (narrow_view or growing_column) {
        const paired = @min(before_keys.len, after_keys.len);
        const first = std.mem.indexOfDiff(u64, before_keys[0..paired], after_keys[0..paired]) orelse return null;
        const end = band.changedEnd(before_keys, after_keys, first, paired);
        if (end - first <= scope.limits.local_px) return .{ .bands = insertion.compactInsertion(before_keys, after_keys, scope.limits.scroll_px, bands) orelse return null, .keys = row_keys };
    }
    const band_bounds: band.Bounds = .{
        .scroll_px = scope.limits.scroll_px,
        .replacement_rows = 2 * scope.limits.local_px,
        // Unchanged columns on the same rows are additional evidence of a
        // local overwrite, especially when repeating lines can match at a pitch.
        .narrow_edit = scope.span.width <= @divFloor(scope.pair.common().width, 2),
        .sample = &.{ .pair = scope.pair, .columns = scope.span },
    };
    const aligned = try matchBands(allocator, &row_keys, band_bounds, bands, filtered, workspace) orelse return null;
    refinement.refineElements(&row_keys, band_bounds, aligned);
    return .{ .bands = aligned, .keys = row_keys };
}

// Aligns rows into caller-owned bands, or returns null for positional comparison.
fn matchBands(allocator: Allocator, row_keys: *const band.KeyPair, bounds: band.Bounds, bands: []band.Band, filtered: []u64, workspace: *Workspace) Allocator.Error!?[]band.Band {
    const before = row_keys.before;
    const after = row_keys.after;
    const scroll_px = bounds.scroll_px;
    const main = search.Problem.init(before, after);
    if (@min(main.before.len, main.after.len) == 0) return null;
    const viewport = before.len == after.len;
    if (viewport and main.prefix != 0) {
        if (shortcutBands(before, after, main.prefix, bounds, bands)) |aligned| return aligned;
    }
    const positional = if (viewport)
        recolor.localEditCost(before, after, main.prefix, bounds)
    else
        null;
    if (viewport and positional == null and main.prefix != 0) {
        if (insertion.clippedInsertion(main, scroll_px, bands)) |aligned| return aligned;
    }
    const overlap = @min(before.len, after.len);
    const raw = try value.reserveUnfilled(band.Match, allocator, &workspace.raw, overlap);
    const budget = search.editBudget(@max(before.len, after.len));
    const counts = &workspace.frequencies;
    const backgrounds = try sharedBackgrounds(allocator, counts, before, after, budget) orelse return null;

    const frontier_len = search.frontierLen(search.editBudget(before.len + after.len));
    const frontier = try value.reserveUnfilled(search.Diagonal, allocator, &workspace.frontier, frontier_len);
    const distance = main.distance(budget, frontier) orelse return null;
    if (positional) |edit| {
        if (localEditWins(edit, before, after, &backgrounds, bounds.sample.pair.before, distance)) return null;
    }
    const equal = main.matches(distance, frontier, raw) orelse return null;
    const content = try value.reserveUnfilled(band.Match, allocator, &workspace.content, equal.len);

    const interior = equal.len != 0 and (equal[equal.len - 1].before != equal.len - 1 or equal[equal.len - 1].after != equal.len - 1);
    const found = contentAnchors(equal, before, &backgrounds, content);
    var count = found.count;

    var first_displacement = if (count > 0) content[0].displacement() else 0;
    if (viewport and first_displacement != 0 and @abs(first_displacement) <= scroll_px) {
        const skip = @abs(first_displacement);
        const before_start = if (first_displacement < 0) skip else 0;
        const after_start = if (first_displacement > 0) skip else 0;
        const rows = overlap - skip;
        const support = shiftSupport(before[before_start..][0..rows], after[after_start..][0..rows], &backgrounds, counts);

        // A short, mostly repeated shift can win Myers' row count by matching
        // background at the expense of content. Check the content-only path
        // before using the shortcut to compare everything at that offset.
        const alternative = if (support.ambiguous)
            anchors.alignContent(before, after, &backgrounds, @max(found.content_rows, support.explained), frontier, raw, filtered)
        else
            null;
        if (alternative) |matches| {
            count = 0;
            for (matches) |m| anchors.extend(content, &count, m);
            first_displacement = content[0].displacement();
        } else if (count == 1 and support.explained >= found.content_rows) {
            var len: usize = 0;
            band.append(bands, &len, .{ .before = before_start, .after = after_start, .removed = rows, .inserted = rows });
            if (first_displacement < 0) assembly.reveal(bands, &len, after, before.len, rows, backgrounds.after);
            return bands[0..len];
        }
    }
    for (content[0..count]) |m| {
        if (m.displacement() != 0) break;
    } else if (viewport or !interior or equal.len != overlap) return null;

    if (viewport and !anchors.hasDisplacedContent(content[0..count], before, after)) return null;

    var footer = count;
    if (viewport and count >= 2) {
        const trimmed = trimFooter(content[0..count], before, after, &backgrounds, bounds);
        count = trimmed.count;
        footer = trimmed.footer;
    }
    return assembly.buildBands(row_keys, bounds, .{
        .rows = content[0..count],
        .footer = footer,
        .first_displacement = first_displacement,
        .backgrounds = backgrounds,
    }, frontier, raw, bands);
}

// The shortcuts a same-height column with an unchanged top tries before any
// search: positional paint, then a panel inserted into either image.
fn shortcutBands(before: band.Keys, after: band.Keys, prefix: usize, bounds: band.Bounds, bands: []band.Band) ?[]band.Band {
    if (recolor.positionalPaintBands(before, after, prefix, bounds, bands)) |aligned| return aligned;
    if (insertion.panelInsertion(before, after, prefix, bounds, bands)) |aligned| return aligned;
    var reversed = bounds;
    const reversed_sample: band.Sample = .{ .pair = value.reversePair(bounds.sample.pair), .columns = bounds.sample.columns };
    reversed.sample = &reversed_sample;
    const aligned = insertion.panelInsertion(after, before, prefix, reversed, bands) orelse return null;
    for (aligned) |*row_band| {
        std.mem.swap(usize, &row_band.before, &row_band.after);
        std.mem.swap(usize, &row_band.removed, &row_band.inserted);
    }
    return aligned;
}

// Returns both images' background keys, or null when more than budget rows
// of the two images have no equal row on the other side. Leaves counts
// holding the after image's key frequencies.
fn sharedBackgrounds(allocator: Allocator, counts: *std.AutoHashMapUnmanaged(u64, usize), before: band.Keys, after: band.Keys, budget: usize) Allocator.Error!?anchors.Backgrounds {
    counts.clearRetainingCapacity();
    // Both key slices come from validated image heights, which fit u32.
    try counts.ensureTotalCapacity(allocator, @intCast(@max(before.len, after.len)));
    const before_background = anchors.background(counts, before);
    var shared: usize = 0;
    for (after) |row| {
        const count = counts.getPtr(row) orelse continue;
        if (count.* == 0) continue;
        count.* -= 1;
        shared += 1;
    }
    if (before.len + after.len - 2 * shared > budget) return null;
    counts.clearRetainingCapacity();
    return .{ .before = before_background, .after = anchors.background(counts, after) };
}

// A local edit's two-sided cost competes with a motion path of distance
// edits plus the penalty for leaving the alignment and returning to it. A
// local overwrite still has same-position ink below it; a change reaching
// the end of the column, or whose first such row is a blank footer row of
// the before image, can be an insertion and clipping, so the edit does not
// win.
fn localEditWins(edit: recolor.LocalEdit, before: band.Keys, after: band.Keys, backgrounds: *const anchors.Backgrounds, image: Image, distance: usize) bool {
    for (before[edit.end..], after[edit.end..], edit.end..) |before_key, after_key, y| {
        if (before_key != after_key or !backgrounds.isContent(before_key)) continue;
        if (chrome.inFooterZone(y, before.len) and pixel.blankBand(image, y, 1, pixel.fullWidth(image))) return false;
        return edit.cost <= distance + 2 * edit.replacement_rows;
    }
    return false;
}

// Joins the matched rows that show content into anchors in content, and
// counts those rows.
fn contentAnchors(equal: []const band.Match, before: band.Keys, backgrounds: *const anchors.Backgrounds, content: []band.Match) struct { count: usize, content_rows: usize } {
    var content_rows: usize = 0;
    var count: usize = 0;
    for (equal) |m| {
        if (!backgrounds.isContent(before[m.before])) continue;
        content_rows += 1;
        anchors.extend(content, &count, m);
    }
    return .{ .count = count, .content_rows = content_rows };
}

// Counts the rows a shift pairs that hold equal content keys, and reports
// whether any of those keys shows more than once in the after image, as
// counts holds its frequencies.
fn shiftSupport(before_rows: band.Keys, after_rows: band.Keys, backgrounds: *const anchors.Backgrounds, counts: *const std.AutoHashMapUnmanaged(u64, usize)) struct { explained: usize, ambiguous: bool } {
    var explained: usize = 0;
    var ambiguous = false;
    for (before_rows, after_rows) |before_key, after_key| {
        if (before_key != after_key or !backgrounds.isContent(before_key)) continue;
        explained += 1;
        if (!ambiguous) ambiguous = (counts.get(before_key) orelse 0) > 1;
    }
    return .{ .explained = explained, .ambiguous = ambiguous };
}

// Compares a stationary footer by position and keeps only the anchors above
// it that remain visible after viewport clipping. Returns the anchors kept
// and the index of the footer's anchor, which equals the count when there is
// none. Asserts at least two anchors.
fn trimFooter(content: []band.Match, before: band.Keys, after: band.Keys, backgrounds: *const anchors.Backgrounds, bounds: band.Bounds) struct { count: usize, footer: usize } {
    std.debug.assert(content.len >= 2);
    var count = content.len;
    var footer = chrome.footerStart(content, before, after, backgrounds, bounds);
    if (footer < count) {
        // Footer edits can break the stationary run into several matches.
        // Compare the entire footer by position, including those edits.
        content[footer].height = before.len - content[footer].before;
        count = footer + 1;
    }

    const after_end = if (footer == count) after.len else content[footer].after;
    const kept = anchors.visibleAnchors(content[0..footer], before, after, after_end, bounds.scroll_px);
    if (kept < footer) {
        if (footer < count) {
            content[kept] = content[footer];
            count = kept + 1;
        } else {
            count = kept;
        }
        footer = kept;
    }
    return .{ .count = count, .footer = footer };
}

test "a gap can replace every row without losing surrounding anchors" {
    const before = [_]u64{ 1, 2, 10, 3, 4, 5, 6, 7, 8 };
    const replacements = [_][]const u64{ &.{ 20, 21, 22, 11 }, &.{ 20, 21, 22 }, &.{11} };
    var after: [before.len + 3]u64 = undefined;
    var bands: [2 * after.len + 1]band.Band = undefined;
    var filtered: [2 * after.len]u64 = undefined;
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before_rows = try canvas.keyRows(&before);
    defer before_rows.deinit();
    for (replacements) |inserted_keys| {
        const size = before.len + inserted_keys.len - 1;
        @memcpy(after[0..2], before[0..2]);
        @memcpy(after[2..][0..inserted_keys.len], inserted_keys);
        @memcpy(after[2 + inserted_keys.len .. size], before[3..]);
        var workspace: Workspace = .{};
        defer workspace.deinit(std.testing.allocator);
        var after_rows = try canvas.keyRows(after[0..size]);
        defer after_rows.deinit();
        const sample: band.Sample = .{ .pair = .{ .before = before_rows.view, .after = after_rows.view }, .columns = .{ .x = 0, .width = 1 } };
        const result = try matchBands(std.testing.allocator, &.{ .before = &before, .after = after[0..size] }, .{ .scroll_px = 2, .replacement_rows = 48, .sample = &sample }, &bands, &filtered, &workspace);
        if (inserted_keys.len == 1) {
            try std.testing.expect(result == null); // Equal-height positional replacement.
            continue;
        }
        const actual = result orelse return error.ExpectedAlignment;
        const expected = [_]band.Band{
            .{ .before = 0, .after = 0, .removed = 2, .inserted = 2 },
            .{ .before = 2, .after = 2, .removed = 1, .inserted = inserted_keys.len },
            .{ .before = 3, .after = 2 + inserted_keys.len, .removed = 6, .inserted = 6 },
        };
        try std.testing.expectEqualDeep(@as([]const band.Band, &expected), @as([]const band.Band, actual));
    }
}

test "a two-row alias does not hide a thirty-row scroll through periodic content" {
    const height = 140;
    const period = 28;
    const scroll_rows = 30;
    var page: [height + scroll_rows]u64 = @splat(0);
    for (0..page.len) |y| {
        if (y % period == 0) page[y] = 1;
    }
    for ([_]usize{ 46, 67, 89, 98, 110 }, 2..) |y, marker| page[y] = marker;
    const before = page[0..height];
    const after = page[scroll_rows..];
    var storage: [2 * height + 1]band.Band = undefined;
    var filtered: [2 * height]u64 = undefined;
    var workspace: Workspace = .{};
    defer workspace.deinit(std.testing.allocator);
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before_rows = try canvas.keyRows(before);
    defer before_rows.deinit();
    var after_rows = try canvas.keyRows(after);
    defer after_rows.deinit();
    const sample: band.Sample = .{ .pair = .{ .before = before_rows.view, .after = after_rows.view }, .columns = .{ .x = 0, .width = 1 } };
    const bands = (try matchBands(std.testing.allocator, &.{ .before = before, .after = after }, .{ .scroll_px = 2, .replacement_rows = 48, .sample = &sample }, &storage, &filtered, &workspace)) orelse return error.NoAlignment;
    for (bands) |row_band| {
        if (row_band.before == 46 and row_band.after == 16 and row_band.paired() > 0) break;
    } else return error.AnchorMisaligned;
    const revealed = bands[bands.len - 1];
    try std.testing.expectEqual(@as(usize, 0), revealed.removed);
    try std.testing.expectEqual(@as(usize, height), revealed.after + revealed.inserted);
    try std.testing.expect(revealed.after <= height - scroll_rows);
}

test "inserting and deleting above a divider preserves the deletion" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const width = 96;
    const height = 120;
    const first = 24;
    const pitch = 16;
    const edge = 72;
    const white = canvas.white;
    const rule: value.Pixel = .{ 130, 134, 140, 255 };
    var before_rows: [height][width]value.Pixel = @splat(@splat(white));
    var after_rows = before_rows;
    for (before_rows[first..edge], first..) |*row, y| {
        @memset(row[24..72], .{ @intCast(y), 90, 40, 255 });
    }
    @memcpy(after_rows[first + pitch .. edge], before_rows[first .. edge - pitch]);
    for (after_rows[first .. first + pitch]) |*row| @memset(row[24..72], .{ 224, 36, 80, 255 });
    for ([_]*[height][width]value.Pixel{ &before_rows, &after_rows }) |pixels| {
        @memset(pixels[edge][20..76], rule);
        for (edge - @divFloor(pitch, 2)..edge - @divFloor(pitch, 2) + 2) |y| {
            pixels[y][12] = rule;
            pixels[y][83] = rule;
        }
    }
    const before_image: value.Image = .{ .width = width, .height = height, .pixels = std.mem.bytesAsSlice(value.Pixel, std.mem.asBytes(&before_rows)) };
    const after_image: value.Image = .{ .width = width, .height = height, .pixels = std.mem.bytesAsSlice(value.Pixel, std.mem.asBytes(&after_rows)) };
    const bounds: band.Bounds = .{ .scroll_px = 2, .replacement_rows = 24, .sample = &.{ .pair = .{ .before = before_image, .after = after_image }, .columns = .{ .x = 24, .width = 48 } } };
    var before_keys: [height]u64 = undefined;
    var after_keys: [height]u64 = undefined;
    keys(before_image, bounds.sample.columns, &before_keys);
    keys(after_image, bounds.sample.columns, &after_keys);
    var bands: [2 * height + 1]band.Band = undefined;
    try std.testing.expect(insertion.panelInsertion(&before_keys, &after_keys, first, bounds, &bands) == null);
    var workspace: Workspace = .{};
    defer workspace.deinit(std.testing.allocator);
    var filtered: [2 * height]u64 = undefined;
    const aligned = (try matchBands(std.testing.allocator, &.{ .before = &before_keys, .after = &after_keys }, bounds, &bands, &filtered, &workspace)) orelse return error.TestUnexpectedResult;
    var removed: usize = 0;
    var inserted: usize = 0;
    for (aligned) |row_band| {
        removed += row_band.removed -| row_band.inserted;
        inserted += row_band.inserted -| row_band.removed;
    }
    try std.testing.expectEqual(@as(usize, pitch), removed);
    try std.testing.expectEqual(@as(usize, pitch), inserted);
}

test {
    std.testing.refAllDecls(@This());
}
