//! Builds comparison bands from matching row anchors.

const std = @import("std");
const band = @import("band.zig");
const search = @import("search.zig");
const chrome = @import("chrome.zig");
const refinement = @import("refinement.zig");
const pixel = @import("../pixel.zig");
const value = @import("../../value.zig");
const Backgrounds = @import("anchors.zig").Backgrounds;

const Anchors = struct {
    rows: []const band.Match,
    footer: usize,
    first_displacement: isize,
    backgrounds: Backgrounds,
};

// A small re-pairing can be caused by repeated rows inside one stroke.
const min_detour_rows = 8;

const detour_scroll_multiplier = 2;

// A short viewport scroll can move through several rows of blank top padding.
const leading_scroll_multiplier = 4;

/// Writes paired and one-sided comparison bands from verified row anchors.
pub fn buildBands(row_keys: *const band.KeyPair, bounds: band.Bounds, anchors: Anchors, frontier: []search.Diagonal, raw: []band.Match, bands: []band.Band) []band.Band {
    const before = row_keys.before;
    const after = row_keys.after;
    const content = anchors.rows;
    const footer = anchors.footer;
    const first_displacement = anchors.first_displacement;
    const backgrounds = anchors.backgrounds;
    const count = content.len;
    const viewport = before.len == after.len;
    const scroll_px = bounds.scroll_px;
    const replacement_rows = @min(refinement.max_replacement_rows, bounds.replacement_rows);
    var len: usize = 0;
    var before_y: usize = 0;
    var after_y: usize = 0;
    var i: usize = 0;
    while (i <= count) : (i += 1) {
        if (i != 0 and i + 1 < count and (before_y != after_y or viewport) and
            shortDetour(content[i], before_y, after_y, scroll_px))
        {
            if (replacementEnd(content[i + 1 .. count], before_y, after_y, replacement_rows)) |skip| {
                const next = content[i + 1 + skip];
                const height = next.before - before_y;
                band.append(bands, &len, .{ .before = before_y, .after = after_y, .removed = height, .inserted = height, .mode = .replacement });
                before_y = next.before;
                after_y = next.after;
                i += skip;
                continue;
            }
        }
        const past_anchors = i == count;
        const m = if (past_anchors) band.Match{ .before = before.len, .after = after.len, .height = 0 } else content[i];
        const unmatched: band.Band = .{ .before = before_y, .after = after_y, .removed = m.before - before_y, .inserted = m.after - after_y };
        const removed = unmatched.removed;
        const inserted = unmatched.inserted;
        const paired = unmatched.paired();
        const shift = value.shift(removed, inserted);
        const under_header = i == 1 and first_displacement == 0 and shift <= scroll_px and
            (paired < shift or !std.mem.eql(u64, before[before_y..][0..shift], after[after_y..][0..shift]));
        const blank_leading = viewport and i == 1 and first_displacement == 0 and before_y == after_y and
            removed > inserted and shift <= leading_scroll_multiplier * scroll_px and
            chrome.inHeaderZone(before_y, before.len) and chrome.scrollPersists(content[0..footer], i) and
            chrome.fixedHeaderPadding(bounds, before_y, m.before);
        // A leading scroll remains in the displacement until the viewport
        // ends. A later insertion can add to that displacement.
        const leading = blank_leading or (viewport and (i == 0 and shift <= scroll_px or under_header) and
            chrome.scrollPersists(content[0..footer], i));
        if (removed == inserted) {
            band.append(bands, &len, .{
                .before = before_y,
                .after = after_y,
                .removed = removed,
                .inserted = inserted,
                .mode = if (i != 0 and !past_anchors and (before_y != after_y or viewport) and removed <= replacement_rows) .replacement else .regular,
            });
        } else if (viewport and (leading or past_anchors or i == footer)) {
            var visible = paired;
            if (!leading and before_y < after_y and !chrome.hasVisibleStripe(before, backgrounds.before, bounds, before_y, paired)) {
                // Some stationary footer rows share the body's backdrop.
                // They remain stationary even when the first anchor is lower.
                const edge = band.changedEnd(before, after, after_y, m.after);
                visible = @min(visible, edge - after_y);
            }
            band.append(bands, &len, .{
                .before = if (leading) m.before - paired else before_y,
                .after = if (leading) m.after - paired else after_y,
                .removed = visible,
                .inserted = visible,
            });
            // A short trimmed run can be the footer's own top strip, which
            // hides the rows that scroll under it. Keys cannot tell that strip
            // from body backdrop, so a deletion landing in a trimmed run of at
            // most replacement_rows rows stays unreported, and a footer strip
            // taller than replacement_rows gets a spurious removed box.
            if (!chrome.joinsFooter(bounds, paired - visible)) band.append(bands, &len, trimmedRemoval(before, after, bounds.sample, before_y + visible, after_y + visible, paired - visible));
            if ((past_anchors or i == footer) and inserted > paired) {
                // A blank tail of paint already shown is dropped by the span's
                // compare, which owns that rule; every tail is revealed here.
                reveal(bands, &len, after[0..m.after], before_y + paired, after_y + paired, backgrounds.after);
            }
        } else {
            const first_band = len;
            const problem = search.Problem.init(before[before_y..m.before], after[after_y..m.after]);
            const edits = problem.distance(search.editBudget(problem.before.len + problem.after.len), frontier);
            const gap = if (edits) |found| problem.matches(found, frontier, raw) orelse &.{} else &.{};
            for (gap) |row| {
                const match_before_y = m.before - removed + row.before;
                const match_after_y = m.after - inserted + row.after;
                band.append(bands, &len, .{ .before = before_y, .after = after_y, .removed = match_before_y - before_y, .inserted = match_after_y - after_y });
                before_y = match_before_y + 1;
                after_y = match_after_y + 1;
            }
            band.append(bands, &len, .{ .before = before_y, .after = after_y, .removed = m.before - before_y, .inserted = m.after - after_y });
            if (shift != 0) {
                const side = unmatched.surplusSide();
                chrome.tagSpacing(bands[first_band..len], row_keys.get(side), backgrounds.get(side), side);
            }
        }
        // Same-offset matches span any edits between their first and last row.
        band.append(bands, &len, .{ .before = m.before, .after = m.after, .removed = m.height, .inserted = m.height });
        before_y = m.before + m.height;
        after_y = m.after + m.height;
    }
    return bands[0..len];
}

/// Appends the visible tail uncovered by a viewport scroll.
pub fn reveal(bands: []band.Band, len: *usize, after: band.Keys, before_end: usize, start: usize, key: ?u64) void {
    band.append(bands, len, .{
        .before = before_end,
        .after = start,
        .removed = 0,
        .inserted = after.len - start,
        .mode = .{ .revealed = if (key) |background_key| std.mem.indexOfScalar(u64, after[0..start], background_key) orelse start -| 1 else start -| 1 },
    });
}

// The before rows a footer trim drops would have scrolled onto stationary
// rows, so whatever they held is gone; a row whose bytes equal the row it
// would have landed on held nothing more. Every other dropped row between the
// first and last such row is removed. Stationary before rows from the first
// trimmed after row on are left to the gap, which pairs them in place.
fn trimmedRemoval(before: band.Keys, after: band.Keys, sample: *const band.Sample, first_y: usize, edge: usize, count: usize) band.Band {
    std.debug.assert(first_y <= edge);
    std.debug.assert(count != 0);
    const dropped = @min(count, edge - first_y);
    std.debug.assert(first_y + dropped <= before.len);
    std.debug.assert(edge + dropped <= after.len);
    var first: usize = 0;
    while (first < dropped and sameLanding(before, after, sample, first_y + first, edge + first)) first += 1;
    var end = dropped;
    while (end > first and sameLanding(before, after, sample, first_y + end - 1, edge + end - 1)) end -= 1;
    return .{ .before = first_y + first, .after = edge, .removed = end - first, .inserted = 0 };
}

// Keys first, so the bytes are read only for rows the keys cannot tell apart.
fn sameLanding(before: band.Keys, after: band.Keys, sample: *const band.Sample, before_y: usize, after_y: usize) bool {
    return before[before_y] == after[after_y] and
        pixel.sameRun(sample.pair.before.rowRun(before_y, sample.columns), sample.pair.after.rowRun(after_y, sample.columns));
}

fn shortDetour(next: band.Match, before_y: usize, after_y: usize, scroll_px: usize) bool {
    const removed = next.before - before_y;
    const inserted = next.after - after_y;
    const shift = value.shift(removed, inserted);
    // A returned shift can still be a real insertion and deletion.
    // Fold only shifts small enough to be alternate matches for one stroke.
    return shift != 0 and (before_y != after_y or shift <= @max(min_detour_rows, detour_scroll_multiplier * scroll_px));
}

// A brief detour through repeated rows can change the alignment's displacement
// more than once. Compare the covered rows together if the shift resumes.
fn replacementEnd(anchors: []const band.Match, before_y: usize, after_y: usize, replacement_rows: usize) ?usize {
    for (anchors, 0..) |anchor, i| {
        const removed = anchor.before - before_y;
        const inserted = anchor.after - after_y;
        if (@max(removed, inserted) > replacement_rows) break;
        if (removed == inserted) return i;
    }
    return null;
}

test "fixed-header scroll reveals its tail, blank or new paint" {
    const row_key = @import("row_key.zig");
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const width = 40;
    const height = 120;
    const header = 10;
    const body = 20;
    const scroll_rows = 6;
    const backdrop = canvas.white;
    var before_rows: [height][width]value.Pixel = @splat(@splat(backdrop));
    var after_rows = before_rows;
    for (before_rows[0..header], after_rows[0..header]) |*a, *b| {
        a.* = @splat(.{ 210, 215, 220, 255 });
        b.* = a.*;
    }
    for (before_rows[body..], body..) |*row, y| {
        for (row[4..36]) |*ink| ink.* = .{ @intCast(y), 90, 40, 255 };
    }
    @memcpy(after_rows[body - scroll_rows .. height - scroll_rows], before_rows[body..]);
    const before_pixels = std.mem.bytesAsSlice(value.Pixel, std.mem.asBytes(&before_rows));
    const after_pixels = std.mem.bytesAsSlice(value.Pixel, std.mem.asBytes(&after_rows));
    const original: value.Image = .{ .width = width, .height = height, .pixels = before_pixels };
    const scrolled: value.Image = .{ .width = width, .height = height, .pixels = after_pixels };
    var before_keys: [height]u64 = undefined;
    var after_keys: [height]u64 = undefined;
    row_key.keys(original, .{ .x = 0, .width = width }, &before_keys);
    const matches = [_]band.Match{
        .{ .before = 0, .after = 0, .height = header },
        .{ .before = body, .after = body - scroll_rows, .height = height - body },
    };
    var bands: [2 * height + 1]band.Band = undefined;
    var frontier: [search.frontierLen(height)]search.Diagonal = undefined;
    var raw: [height]band.Match = undefined;
    for ([_]bool{ false, true }) |has_content| {
        if (has_content) for (after_rows[height - scroll_rows ..]) |*row| {
            @memset(row[4..36], .{ 112, 96, 60, 255 });
        };
        row_key.keys(scrolled, .{ .x = 0, .width = width }, &after_keys);
        const result = buildBands(&.{ .before = &before_keys, .after = &after_keys }, .{ .scroll_px = 2, .replacement_rows = 24, .sample = &.{ .pair = .{ .before = original, .after = scrolled }, .columns = .{ .x = 0, .width = width } } }, .{
            .rows = &matches,
            .footer = matches.len,
            .first_displacement = 0,
            .backgrounds = .{ .before = before_keys[header], .after = after_keys[header] },
        }, &frontier, &raw, &bands);
        try std.testing.expectEqual(@as(usize, 4), result.len);
        for (result[0..3]) |row_band| try std.testing.expectEqual(row_band.removed, row_band.inserted);
        try std.testing.expectEqual(@as(usize, scroll_rows), result[2].before - result[2].after);
        try std.testing.expectEqual(@as(usize, height - scroll_rows), result[3].after);
        try std.testing.expectEqual(@as(usize, scroll_rows), result[3].inserted);
        try std.testing.expect(result[3].mode == .revealed);
    }
}

test "a footer trim's removal reaches dropped rows whose keys alone match" {
    const width = 4;
    const height = 8;
    const blank: value.Pixel = .{ 255, 255, 255, 255 };
    var before_pixels: [height * width]value.Pixel = @splat(blank);
    const after_pixels: [height * width]value.Pixel = @splat(blank);
    // Before rows 0..4 drop onto after rows 4..8. Row 2 is a deletion its
    // key shows; rows 0 and 3, at either end, keep the blank key but are inked.
    for ([_]usize{ 0, 3 }) |y| before_pixels[y * width] = .{ 0, 0, 0, 255 };
    var before_keys: [height]u64 = @splat(0);
    const after_keys: [height]u64 = @splat(0);
    before_keys[2] = 1;
    const sample: band.Sample = .{
        .pair = .{
            .before = .{ .width = width, .height = height, .pixels = &before_pixels },
            .after = .{ .width = width, .height = height, .pixels = &after_pixels },
        },
        .columns = .{ .x = 0, .width = width },
    };
    const removal = trimmedRemoval(&before_keys, &after_keys, &sample, 0, 4, 4);
    try std.testing.expectEqual(band.Band{ .before = 0, .after = 4, .removed = 4, .inserted = 0 }, removal);
}

test {
    std.testing.refAllDecls(@This());
}
