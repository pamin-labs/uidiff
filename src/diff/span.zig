//! Aligns the changed span, or its column groups, and has their bands compared.
const std = @import("std");
const value = @import("../value.zig");
const columns = @import("columns.zig");
const pixel = @import("pixel.zig");
const rows = @import("rows.zig");
const bands = @import("span/bands.zig");
const motion = @import("span/motion.zig");
const Workspace = @import("span/workspace.zig").Workspace;
/// The candidate boxes, moves and revealed content one comparison gathers.
pub const Evidence = @import("span/evidence.zig").Evidence;
const Allocator = std.mem.Allocator;
const Scope = @import("scope.zig").Scope;

// Short conflicting offsets can come from independent column groups.
const short_shift_rows = 16;

/// Gathers changed bands, moves and revealed content across the changed
/// columns into the evidence. Asserts the evidence starts empty.
pub fn collect(allocator: Allocator, evidence: *Evidence, scope: Scope) Allocator.Error!void {
    const before = scope.pair.before;
    const after = scope.pair.after;
    var workspace: Workspace = try .init(allocator, scope.pair);
    defer workspace.deinit(allocator);
    var aligned = try workspace.alignScope(allocator, scope);
    const ambiguous = if (aligned) |whole| mixedShifts(whole.bands) else true;
    if (scope.span.width > columns.min_gutter_px and (ambiguous or hasFlatEdge(scope))) {
        // columns.partition sets every column first.
        const stationary = try value.allocUnfilled(bool, allocator, scope.span.width);
        defer value.freeUnfilled(bool, allocator, stationary);
        var parts = columns.partition(scope.pair, scope.span, stationary);
        if (parts.next()) |first| if (first.span.width != scope.span.width and
            (ambiguous or anyGroup(first, parts, scope.pair, flatColumn)))
        {
            if (before.height == after.height and !anyGroup(first, parts, scope.limits.local_px, widerThanLimit)) {
                workspace.releaseAlignment(allocator);
                return bands.compareSpan(allocator, &evidence.collector, &evidence.revealed, scope, null, &workspace);
            }
            const preserved = if (aligned) |global| try allocator.dupe(rows.Band, global.bands) else &.{};
            defer allocator.free(preserved);
            // The parts' alignments overwrite the keys the global bands pair rows by.
            const preserved_keys = if (aligned != null) try allocator.dupe(u64, workspace.rowKeys()) else &.{};
            defer allocator.free(preserved_keys);
            const empty = evidence.snapshot();
            var has_movement = false;
            var part = first;
            while (true) {
                const local: Scope = .{ .pair = scope.pair, .span = part.span, .limits = scope.limits, .lane = part.lane, .part = .group };
                // A strip as narrow as the replacement gap may be only the
                // edge of a card, and a flat group has no motion of its own.
                // Give both positional comparison unless the whole span
                // explains a move.
                const local_aligned = if (alignsAlone(scope.limits.local_px, scope.pair, part))
                    try workspace.alignScope(allocator, local)
                else
                    null;
                const column_moved = if (local_aligned) |alignment|
                    try motion.gatherColumnMoves(allocator, &evidence.moves, local, alignment)
                else
                    false;
                has_movement = has_movement or column_moved;
                try bands.compareSpan(allocator, &evidence.collector, &evidence.revealed, local, if (column_moved) local_aligned else null, &workspace);
                part = parts.next() orelse break;
            }
            if (has_movement) return;
            evidence.restore(empty);
            if (aligned) |*global| {
                @memcpy(workspace.bands[0..preserved.len], preserved);
                @memcpy(workspace.rowKeys(), preserved_keys);
                global.bands = workspace.bands[0..preserved.len];
            }
        };
    }
    workspace.releaseAlignment(allocator);
    if (aligned) |alignment| try motion.gatherMoves(allocator, &evidence.moves, scope, alignment.bands);
    try bands.compareSpan(allocator, &evidence.collector, &evidence.revealed, scope, aligned, &workspace);
}

fn mixedShifts(aligned_bands: []const rows.Band) bool {
    var first_displacement: ?isize = null;
    var brief = false;
    var different = false;
    for (aligned_bands) |band| {
        const height = band.paired();
        if (height == 0 or band.before == band.after) continue;
        const displacement = value.displacement(band.before, band.after);
        if (first_displacement == null) first_displacement = displacement;
        different = different or displacement != first_displacement.?;
        brief = brief or height < short_shift_rows;
        if (brief and different) return true;
    }
    return false;
}

// A blank flank can contain a position-only edit even when the main content
// has one convincing displacement. Probe those columns before scanning gutters.
fn hasFlatEdge(scope: Scope) bool {
    const left: value.ColumnRange = .{ .x = scope.span.x, .width = 1 };
    const right: value.ColumnRange = .{ .x = scope.span.end() - 1, .width = 1 };
    for ([_]value.ColumnRange{ left, right }) |edge| {
        for ([_]value.Image{ scope.pair.before, scope.pair.after }) |image| {
            if (pixel.uniformRows(image, edge)) return true;
        }
    }
    return false;
}

// Reports whether `first` or a group still to come in `rest` satisfies
// `predicate`. `rest` is a copy, so the caller's partition does not advance.
fn anyGroup(first: columns.Group, rest: columns.Partition, context: anytype, comptime predicate: fn (@TypeOf(context), columns.Group) bool) bool {
    var group = first;
    var remaining = rest;
    while (!predicate(context, group)) group = remaining.next() orelse return false;
    return true;
}

// A group with the same row throughout one image supplies no evidence of
// motion. It must not take its displacement from adjacent content.
fn flatColumn(pair: value.Pair, group: columns.Group) bool {
    return pixel.uniformRows(pair.before, group.span) or pixel.uniformRows(pair.after, group.span);
}

// A group takes its own alignment only when it is wider than the replacement
// gap and not flat; otherwise it is compared by position.
fn alignsAlone(local_px: usize, pair: value.Pair, group: columns.Group) bool {
    return widerThanLimit(local_px, group) and !flatColumn(pair, group);
}

fn widerThanLimit(local_px: usize, group: columns.Group) bool {
    return group.span.width > local_px;
}

test "a flat or narrow group is compared by position, not aligned alone" {
    const width = 8;
    const height = 3;
    const ink: value.Pixel = .{ 9, 9, 9, 255 };
    const blank: [width * height]value.Pixel = @splat(.{ 255, 255, 255, 255 });
    var inked = blank;
    inked[width + 1] = ink;
    const flat: value.Image = .{ .width = width, .height = height, .pixels = &blank };
    const varied: value.Image = .{ .width = width, .height = height, .pixels = &inked };
    const wide: columns.Group = .{ .span = .{ .x = 0, .width = width }, .lane = .{ .x = 0, .width = width } };
    const narrow: columns.Group = .{ .span = .{ .x = 0, .width = 2 }, .lane = .{ .x = 0, .width = 2 } };
    try std.testing.expect(alignsAlone(2, .{ .before = varied, .after = varied }, wide));
    try std.testing.expect(!alignsAlone(2, .{ .before = flat, .after = varied }, wide));
    try std.testing.expect(!alignsAlone(2, .{ .before = varied, .after = flat }, wide));
    try std.testing.expect(!alignsAlone(2, .{ .before = varied, .after = varied }, narrow));
}

test "any group tests the first group and the rest without advancing the partition" {
    // Changed columns 4, 30 and 4 wide, split by two minimum-width gutters.
    var stationary: [4 + columns.min_gutter_px + 30 + columns.min_gutter_px + 4]bool = @splat(false);
    @memset(stationary[4..][0..columns.min_gutter_px], true);
    @memset(stationary[4 + columns.min_gutter_px + 30 ..][0..columns.min_gutter_px], true);
    var parts: columns.Partition = .{ .left = 0, .stationary = &stationary, .extent = stationary.len };
    const first = parts.next().?;
    try std.testing.expectEqual(@as(usize, 4), first.span.width);
    try std.testing.expect(anyGroup(first, parts, @as(usize, 3), widerThanLimit));
    try std.testing.expect(anyGroup(first, parts, @as(usize, 20), widerThanLimit));
    try std.testing.expect(!anyGroup(first, parts, @as(usize, 30), widerThanLimit));
    try std.testing.expectEqual(@as(usize, 30), parts.next().?.span.width);
}

test {
    std.testing.refAllDecls(@This());
}
