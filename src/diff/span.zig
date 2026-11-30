//! Aligns changed columns and compares their paired and unpaired rows.
const std = @import("std");
const value = @import("../value.zig");
const columns = @import("columns.zig");
const pixel = @import("pixel.zig");
const regions = @import("regions.zig");
const rows = @import("rows.zig");
const bands = @import("span/bands.zig");
const motion = @import("span/motion.zig");
const CompareBuffers = @import("span/workspace.zig").CompareBuffers;
const Allocator = std.mem.Allocator;
const Collector = regions.Collector;
const Scope = @import("scope.zig").Scope;

// Short conflicting offsets can come from independent column groups.
const short_shift_rows = 16;

/// Collects changed bands, moves and revealed content across the changed
/// columns. Asserts the collector, moves and revealed start empty.
pub fn collect(allocator: Allocator, collector: *Collector, moves: *std.ArrayList(value.Move), revealed: *std.ArrayList(value.Revealed), scope: Scope) Allocator.Error!void {
    const before = scope.pair.before;
    const after = scope.pair.after;
    const row_count = before.height + after.height;
    // rows.alignScope writes each row key and filtered key before reading it, and the
    // band builder writes each band it returns.
    const storage = try value.allocUnfilled(u64, allocator, 2 * row_count);
    defer value.freeUnfilled(u64, allocator, storage);
    const keys = storage[0..row_count];
    const before_keys = keys[0..before.height];
    const after_keys = keys[before.height..];
    const filtered = storage[row_count..];
    const band_storage = try value.allocUnfilled(rows.Band, allocator, row_count + 1);
    defer value.freeUnfilled(rows.Band, allocator, band_storage);

    var buffers: CompareBuffers = .{};
    defer buffers.deinit(allocator);
    var aligned = try rows.alignScope(allocator, scope, before_keys, after_keys, band_storage, filtered, &buffers.alignment);
    const ambiguous = if (aligned) |whole| mixedShifts(whole.bands) else true;
    if (scope.span.width > columns.min_gutter and (ambiguous or hasFlatEdge(scope))) {
        // columns.partition sets every column first.
        const stationary = try value.allocUnfilled(bool, allocator, scope.span.width);
        defer value.freeUnfilled(bool, allocator, stationary);
        var parts = columns.partition(scope.pair, scope.span, stationary);
        if (parts.next()) |first| if (first.span.width != scope.span.width and
            (ambiguous or hasFlatColumn(scope.pair, first, parts)))
        {
            if (before.height == after.height and !hasColumnWiderThanLimit(first, parts, scope.limits.local_px)) {
                buffers.alignment.deinit(allocator);
                return bands.compareSpan(allocator, collector, revealed, scope, null, &buffers);
            }
            const preserved = if (aligned) |global| try allocator.dupe(rows.Band, global.bands) else &.{};
            defer allocator.free(preserved);
            // The parts' alignments overwrite the keys the global bands pair rows by.
            const preserved_keys = if (aligned != null) try allocator.dupe(u64, keys) else &.{};
            defer allocator.free(preserved_keys);
            // Restoring the collector's header drops what the parts add,
            // which holds only while collect starts from nothing.
            std.debug.assert(collector.len == 0);
            std.debug.assert(moves.items.len == 0);
            std.debug.assert(revealed.items.len == 0);
            const empty = collector.*;
            var has_movement = false;
            var part = first;
            while (true) {
                const local: Scope = .{ .pair = scope.pair, .span = part.span, .bounds = part.span, .limits = scope.limits, .frame = part.lane };
                // A strip as narrow as the replacement gap may be only the
                // edge of a card. Give it the same positional comparison as
                // a stationary group unless the whole span explains a move.
                const local_aligned = if (part.span.width <= scope.limits.local_px)
                    null
                else
                    try rows.alignScope(allocator, local, before_keys, after_keys, band_storage, filtered, &buffers.alignment);
                const column_moved = if (local_aligned) |alignment|
                    try motion.gatherColumnMoves(allocator, moves, local, alignment)
                else
                    false;
                has_movement = has_movement or column_moved;
                try bands.compareSpan(allocator, collector, revealed, local, if (column_moved) local_aligned else null, &buffers);
                part = parts.next() orelse break;
            }
            if (has_movement) return;
            collector.* = empty;
            moves.clearRetainingCapacity();
            revealed.clearRetainingCapacity();
            if (aligned) |*global| {
                @memcpy(band_storage[0..preserved.len], preserved);
                @memcpy(keys, preserved_keys);
                global.bands = band_storage[0..preserved.len];
            }
        };
    }
    buffers.alignment.deinit(allocator);
    if (aligned) |alignment| try motion.gatherMoves(allocator, moves, scope, alignment.bands);
    try bands.compareSpan(allocator, collector, revealed, scope, aligned, &buffers);
}

fn mixedShifts(aligned_bands: []const rows.Band) bool {
    var shift: ?isize = null;
    var brief = false;
    var different = false;
    for (aligned_bands) |band| {
        const length = @min(band.removed, band.added);
        if (length == 0 or band.before == band.after) continue;
        const offset = value.displacement(band.before, band.after);
        if (shift == null) shift = offset;
        different = different or offset != shift.?;
        brief = brief or length < short_shift_rows;
        if (brief and different) return true;
    }
    return false;
}

// A blank flank can contain a position-only edit even when the main content
// has one convincing displacement. Probe those columns before scanning gutters.
fn hasFlatEdge(scope: Scope) bool {
    const left: pixel.Span = .{ .left = scope.span.left, .width = 1 };
    const right: pixel.Span = .{ .left = scope.span.left + scope.span.width - 1, .width = 1 };
    for ([_]pixel.Span{ left, right }) |edge| {
        for ([_]value.Image{ scope.pair.before, scope.pair.after }) |image| {
            if (pixel.uniformRows(image, edge)) return true;
        }
    }
    return false;
}

// A group with the same row throughout one image supplies no evidence of
// motion. It must not take its displacement from adjacent content.
fn hasFlatColumn(pair: value.Pair, first: columns.Group, trailing: columns.Partition) bool {
    var group = first;
    var rest = trailing;
    while (true) {
        if (pixel.uniformRows(pair.before, group.span) or pixel.uniformRows(pair.after, group.span)) return true;
        group = rest.next() orelse return false;
    }
}

fn hasColumnWiderThanLimit(first: columns.Group, tail: columns.Partition, limit: usize) bool {
    var group = first;
    var rest = tail;
    while (group.span.width <= limit) group = rest.next() orelse return false;
    return true;
}

test {
    std.testing.refAllDecls(@This());
}
