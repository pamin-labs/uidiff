//! Extracts and verifies the foreground anchors of an alignment.

const std = @import("std");
const band = @import("band.zig");
const search = @import("search.zig");
const value = @import("../../value.zig");

/// Both images' most frequent row keys, if any: rows showing either one are
/// background, not content.
pub const Backgrounds = struct {
    before: ?u64,
    after: ?u64,

    /// Reports whether a row key differs from both images’ background keys.
    pub fn isContent(self: *const Backgrounds, key: u64) bool {
        return key != self.before and key != self.after;
    }

    /// Returns the background key of the selected side.
    pub fn get(self: *const Backgrounds, side: value.Side) ?u64 {
        return switch (side) {
            .before => self.before,
            .after => self.after,
        };
    }
};

/// Checks whether at least one anchor contains distinct moved content.
pub fn hasDisplacedContent(anchors: []const band.Match, before: band.Keys, after: band.Keys) bool {
    for (anchors) |anchor| {
        if (anchor.displacement() == 0) continue;
        var left_source = false;
        var reached_target = false;
        for (0..anchor.height) |row| {
            const before_y = anchor.before + row;
            const after_y = anchor.after + row;
            if (before[before_y] != after[after_y]) continue;
            // A repeat left in place is equally good evidence for a local
            // edit. The two ends of a moved solid run can differ on
            // different rows when their ranges overlap.
            left_source = left_source or before[before_y] != after[before_y];
            reached_target = reached_target or before[after_y] != after[after_y];
            if (left_source and reached_target) return true;
        }
    }
    return false;
}

/// Returns how many anchors remain visible after viewport clipping.
// Once a run fixes the insertion's displacement, rows below the old
// viewport edge cannot anchor its remaining visible tail. A repeat there
// would otherwise pull the alignment back down and turn clipping into removal.
pub fn visibleAnchors(content: []const band.Match, before: band.Keys, after: band.Keys, after_end: usize, scroll_px: usize) usize {
    if (content.len < 2) return content.len;
    for (content[0 .. content.len - 1], content[1..], 1..) |m, next, kept| {
        if (m.after <= m.before) continue;
        const shift = m.after - m.before;
        if (shift <= scroll_px or next.before < after_end - shift) continue;
        if (next.displacement() == 0) {
            // A stationary tail can establish that a deletion cancelled
            // the shift before the edge. A repeat already explained by
            // the shifted alignment is not new evidence.
            var different: usize = 0;
            for (next.after..next.after + next.height) |y| {
                different += @intFromBool(before[y - shift] != after[y]);
                if (different > scroll_px) break;
            }
            if (different > scroll_px) continue;
        }
        return kept;
    }
    return content.len;
}

/// Appends a matching row, extending the preceding run when contiguous.
pub fn extend(content: []band.Match, count: *usize, m: band.Match) void {
    if (count.* > 0 and content[count.* - 1].displacement() == m.displacement()) {
        content[count.* - 1].height = m.before - content[count.* - 1].before + 1;
    } else {
        content[count.*] = m;
        count.* += 1;
    }
}

/// Aligns the foreground keys and restores their original row indices.
pub fn alignContent(before: band.Keys, after: band.Keys, backgrounds: *const Backgrounds, explained: usize, frontier: []search.Diagonal, raw: []band.Match, filtered: []u64) ?[]const band.Match {
    const before_keys = selectContent(before, backgrounds, filtered[0..before.len]);
    const after_keys = selectContent(after, backgrounds, filtered[before.len..]);
    if (@min(before_keys.len, after_keys.len) <= explained) return null;

    const problem = search.Problem.init(before_keys, after_keys);
    const edits = problem.distance(search.editBudget(@max(before_keys.len, after_keys.len)), frontier) orelse return null;
    // The lengths less the edits are twice the matches, as search.matches says.
    if (@divExact(before_keys.len + after_keys.len - edits, 2) <= explained) return null;
    const matches = problem.matches(edits, frontier, raw) orelse return null;
    restoreRows(before, backgrounds, raw[0..matches.len], .before);
    restoreRows(after, backgrounds, raw[0..matches.len], .after);
    return matches;
}

/// Finds the most frequent row key in the supplied image.
pub fn background(counts: *std.AutoHashMapUnmanaged(u64, usize), rows: band.Keys) ?u64 {
    var key: ?u64 = null;
    var best: usize = 1;
    for (rows) |row| {
        const entry = counts.getOrPutAssumeCapacity(row);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        if (entry.value_ptr.* > best) {
            best = entry.value_ptr.*;
            key = row;
        }
    }
    return key;
}

fn selectContent(input: band.Keys, backgrounds: *const Backgrounds, output: []u64) band.Keys {
    var len: usize = 0;
    for (input) |key| {
        if (!backgrounds.isContent(key)) continue;
        output[len] = key;
        len += 1;
    }
    return output[0..len];
}

fn restoreRows(input: band.Keys, backgrounds: *const Backgrounds, matches: []band.Match, comptime side: value.Side) void {
    var selected: usize = 0;
    var next: usize = 0;
    for (input, 0..) |key, row| {
        if (next == matches.len) break;
        if (!backgrounds.isContent(key)) continue;
        if (@field(matches[next], @tagName(side)) == selected) {
            @field(matches[next], @tagName(side)) = row;
            next += 1;
        }
        selected += 1;
    }
}

test {
    std.testing.refAllDecls(@This());
}
