//! Detects insertions followed by exact shifted rows and viewport clipping.

const std = @import("std");
const band = @import("band.zig");
const search = @import("search.zig");
const cards = @import("../cards.zig");
const pixel = @import("../pixel.zig");

const min_panel_evidence_rows = 4;

/// Maximum row displacement examined for a clipped or compact panel.
pub const max_panel_shift_rows = 512;

const max_panel_candidates = 8;

/// Matches a compact insertion when the rest of the column shifts exactly.
pub fn compactInsertion(before: band.Keys, after: band.Keys, scroll_px: usize, bands: []band.Band) ?[]band.Band {
    if (before.len != after.len) return null;
    const problem = search.Problem.init(before, after);
    if (problem.before.len < 2) return null;
    const aligned = clippedInsertion(problem, scroll_px, bands) orelse return null;
    const gap = aligned[1];
    if (std.mem.allEqual(u64, after[gap.after..gap.rows(.after).end()], after[after.len - 1])) return null;
    return aligned;
}

/// Detects a shifted list whose tail is clipped by a stationary panel.
// Some panels contain long stretches of repeated paint. Their exact moving
// rows can account for fewer edits than the stationary background in Myers.
pub fn panelInsertion(before: band.Keys, after: band.Keys, first: usize, bounds: band.Bounds, bands: []band.Band) ?[]band.Band {
    const sample = bounds.sample;
    const image = sample.pair.before;
    const changed_end = band.changedEnd(before, after, first, before.len);
    if (changed_end == before.len) return null;
    const end = @min(changed_end, first + max_panel_shift_rows + 1);
    var candidate = first + bounds.scroll_px + 1;
    for (0..max_panel_candidates) |_| {
        if (candidate >= end) return null;
        const start = std.mem.indexOfScalarPos(u64, after[0..end], candidate, before[first]) orelse return null;
        candidate = start + 1;
        const shift = start - first;
        const available = after.len - start;
        const height = std.mem.indexOfDiff(u64, before[first..][0..available], after[start..]) orelse available;
        const edge = start + height;
        if (edge < changed_end or height < shift or edge == after.len) continue;

        // A fixed closing rule explains displaced content falling behind
        // the frame. Without that rule, require the lost tail to be paint.
        const inset = sample.columns;
        const closed_panel = edge == changed_end and cards.closesRoundedPanel(image, inset, edge, shift);
        if (!closed_panel) {
            if (height < 2 * shift or before[edge - shift - 1] != before[edge - shift] or
                !pixel.blankBand(image, edge - shift, shift, sample.columns)) continue;
        }
        var moved_rows: usize = 0;
        for (before[first..][0..height], before[start..edge]) |source, stationary| {
            moved_rows += @intFromBool(source != stationary);
            if (moved_rows >= min_panel_evidence_rows) break;
        }
        if (moved_rows < min_panel_evidence_rows) continue;
        bands[0] = .{ .before = 0, .after = 0, .removed = first, .inserted = first, .mode = .hash_match };
        bands[1] = .{ .before = first, .after = first, .removed = 0, .inserted = shift, .mode = if (closed_panel) .element else .regular };
        bands[2] = .{ .before = first, .after = start, .removed = height, .inserted = height, .mode = .hash_match };
        bands[3] = .{ .before = edge, .after = edge, .removed = after.len - edge, .inserted = after.len - edge, .mode = .hash_match };
        return bands[0..4];
    }
    return null;
}

/// Aligns an inserted band followed by a byte-exact shifted tail.
// A single insertion followed by an exact shifted tail needs no Myers
// frontier. Use the first distinct row as the candidate shift's anchor.
pub fn clippedInsertion(problem: search.Problem, scroll_px: usize, bands: []band.Band) ?[]band.Band {
    const before_keys = problem.before;
    const after_keys = problem.after;
    const marker = for (before_keys[1..], 1..) |key, y| {
        if (key != before_keys[0]) break y;
    } else return null;
    const at = std.mem.indexOfScalarPos(u64, after_keys, marker + 1, before_keys[marker]) orelse return null;
    const shift = at - marker;
    const budget = search.editBudget(before_keys.len + problem.prefix);
    if (shift <= scroll_px or shift > @divFloor(budget, 2) or !std.mem.eql(u64, before_keys[0 .. before_keys.len - shift], after_keys[shift..])) return null;
    const prefix = problem.prefix;
    bands[0] = .{ .before = 0, .after = 0, .removed = prefix, .inserted = prefix, .mode = .hash_match };
    bands[1] = .{ .before = prefix, .after = prefix, .removed = 0, .inserted = shift };
    bands[2] = .{ .before = prefix, .after = prefix + shift, .removed = before_keys.len - shift, .inserted = before_keys.len - shift, .mode = .hash_match };
    return bands[0..3];
}

test {
    std.testing.refAllDecls(@This());
}
