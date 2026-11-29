//! Aligns changed columns and compares their paired and unpaired rows.
const std = @import("std");
const value = @import("../value.zig");
const columns = @import("columns.zig");
const mask = @import("mask.zig");
const motion = @import("motion.zig");
const pixel = @import("pixel.zig");
const regions = @import("regions.zig");
const rows = @import("rows.zig");
const unpaired = @import("unpaired.zig");
const yiq = @import("yiq.zig");
const Allocator = std.mem.Allocator;
const Box = value.Box;
const Collector = regions.Collector;
const Pixel = value.Pixel;
const Raster = yiq.Raster;

const Scratch = mask.Scratch;

const CompareBuffers = struct {
    mask: []mask.Cell = &.{},
    seeds: []u32 = &.{},
    changes: []rows.Band = &.{},
    alignment: rows.Workspace = .{},

    fn deinit(self: *CompareBuffers, allocator: Allocator) void {
        self.alignment.deinit(allocator);
        value.freeUnfilled(rows.Band, allocator, self.changes);
        value.freeUnfilled(u32, allocator, self.seeds);
        value.freeUnfilled(mask.Cell, allocator, self.mask);
    }

    fn prepare(self: *CompareBuffers, allocator: Allocator, area: usize) Allocator.Error!Scratch {
        const seed_rows = @max(1, @min(regions.max_fill_seeds, area));
        if (area > self.mask.len) {
            // Remapping lets the allocator reuse the storage. If it cannot,
            // release the old mask first because yiq.mask overwrites every cell.
            self.mask = allocator.remap(self.mask, area) orelse grow: {
                value.freeUnfilled(mask.Cell, allocator, self.mask);
                self.mask = &.{};
                break :grow try value.allocUnfilled(mask.Cell, allocator, area);
            };
        }
        const seeds = try value.reserveUnfilled(u32, allocator, &self.seeds, seed_rows);
        return .{ .cells = self.mask[0..area], .seeds = seeds };
    }
};

// Short conflicting offsets can come from independent column groups.
const short_shift_rows = 16;
/// Rows on each side of a replacement that may hold part of a split edit.
const replacement_context_rows = 4;

/// Collects changed bands, moves and revealed content across the changed
/// columns. Asserts the collector, moves and revealed start empty.
pub fn collect(allocator: Allocator, collector: *Collector, moves: *std.ArrayList(value.Move), revealed: *std.ArrayList(value.Revealed), scope: columns.Scope, scroll_limit_px: usize) Allocator.Error!void {
    const before = scope.pair.before;
    const after = scope.pair.after;
    const row_count = before.height + after.height;
    // alignSpan writes each row key and filtered key before reading it, and the
    // band builder writes each band it returns.
    const storage = try value.allocUnfilled(u64, allocator, 2 * row_count);
    defer value.freeUnfilled(u64, allocator, storage);
    const keys = storage[0..row_count];
    const before_keys = keys[0..before.height];
    const after_keys = keys[before.height..];
    const filtered = storage[row_count..];
    const bands = try value.allocUnfilled(rows.Band, allocator, row_count + 1);
    defer value.freeUnfilled(rows.Band, allocator, bands);

    var buffers: CompareBuffers = .{};
    defer buffers.deinit(allocator);
    const local_limit_px: usize = collector.localLimit();
    var aligned = try alignSpan(allocator, scope, scroll_limit_px, local_limit_px, before_keys, after_keys, bands, filtered, &buffers.alignment);
    const ambiguous = if (aligned) |whole| mixedShifts(whole.bands) else true;
    if (scope.span.width > columns.min_gutter and (ambiguous or hasFlatEdge(scope))) {
        // columns.partition sets every column first.
        const stationary = try value.allocUnfilled(bool, allocator, scope.span.width);
        defer value.freeUnfilled(bool, allocator, stationary);
        var parts = columns.partition(scope.pair, scope.span, stationary);
        if (parts.next()) |first| if (first.span.width != scope.span.width and
            (ambiguous or hasFlatColumn(scope.pair, first, parts)))
        {
            if (before.height == after.height and !hasColumnWiderThanLimit(first, parts, local_limit_px)) {
                buffers.alignment.deinit(allocator);
                return compareSpan(allocator, collector, revealed, scope, null, &buffers);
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
                const local: columns.Scope = .{ .pair = scope.pair, .span = part.span, .bounds = part.span, .frame = part.lane };
                // A strip as narrow as the replacement gap may be only the
                // edge of a card. Give it the same positional comparison as
                // a stationary group unless the whole span explains a move.
                const local_aligned = if (part.span.width <= local_limit_px)
                    null
                else
                    try alignSpan(allocator, local, scroll_limit_px, local_limit_px, before_keys, after_keys, bands, filtered, &buffers.alignment);
                const column_moved = if (local_aligned) |alignment|
                    try motion.gatherColumnMoves(allocator, moves, local, alignment, scroll_limit_px)
                else
                    false;
                has_movement = has_movement or column_moved;
                try compareSpan(allocator, collector, revealed, local, if (column_moved) local_aligned else null, &buffers);
                part = parts.next() orelse break;
            }
            if (has_movement) return;
            collector.* = empty;
            moves.clearRetainingCapacity();
            revealed.clearRetainingCapacity();
            if (aligned) |*global| {
                @memcpy(bands[0..preserved.len], preserved);
                @memcpy(keys, preserved_keys);
                global.bands = bands[0..preserved.len];
            }
        };
    }
    buffers.alignment.deinit(allocator);
    if (aligned) |alignment| try motion.gatherMoves(allocator, moves, scope, alignment.bands);
    try compareSpan(allocator, collector, revealed, scope, aligned, &buffers);
}

fn mixedShifts(bands: []const rows.Band) bool {
    var shift: ?isize = null;
    var brief = false;
    var different = false;
    for (bands) |band| {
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
fn hasFlatEdge(scope: columns.Scope) bool {
    const left: columns.Span = .{ .left = scope.span.left, .width = 1 };
    const right: columns.Span = .{ .left = scope.span.left + scope.span.width - 1, .width = 1 };
    return columns.sameRows(scope.pair.before, left) or columns.sameRows(scope.pair.after, left) or
        columns.sameRows(scope.pair.before, right) or columns.sameRows(scope.pair.after, right);
}

// A group with the same row throughout one image supplies no evidence of
// motion. It must not take its displacement from adjacent content.
fn hasFlatColumn(pair: value.Pair, first: columns.Group, trailing: columns.Partition) bool {
    var group = first;
    var rest = trailing;
    while (true) {
        if (columns.sameRows(pair.before, group.span) or columns.sameRows(pair.after, group.span)) return true;
        group = rest.next() orelse return false;
    }
}

fn hasColumnWiderThanLimit(first: columns.Group, tail: columns.Partition, limit: usize) bool {
    var group = first;
    var rest = tail;
    while (group.span.width <= limit) group = rest.next() orelse return false;
    return true;
}

// Hashes the span's rows into old_keys and new_keys, then aligns them.
fn alignSpan(allocator: Allocator, scope: columns.Scope, scroll_limit_px: usize, local_limit_px: usize, old_keys: []u64, new_keys: []u64, bands: []rows.Band, filtered: []u64, workspace: *rows.Workspace) Allocator.Error!?rows.Aligned {
    rows.keys(scope.pair.before, scope.span.left, scope.span.width, old_keys);
    rows.keys(scope.pair.after, scope.span.left, scope.span.width, new_keys);
    return alignKeys(allocator, scope, scroll_limit_px, local_limit_px, old_keys, new_keys, bands, filtered, workspace);
}

// Aligns the span's rows by their keys, or returns null for positional comparison.
fn alignKeys(allocator: Allocator, scope: columns.Scope, scroll_limit_px: usize, local_limit_px: usize, old_keys: []const u64, new_keys: []const u64, bands: []rows.Band, filtered: []u64, workspace: *rows.Workspace) Allocator.Error!?rows.Aligned {
    if (scope.frame != null and (std.mem.allEqual(u64, old_keys, old_keys[0]) or
        std.mem.allEqual(u64, new_keys, new_keys[0]))) return null;
    // A compact change is local motion, even if re-pairing its two edges
    // happens to match a few rows at a different offset.
    const narrow_view = (scope.frame != null or old_keys.len == new_keys.len) and scope.span.width <= local_limit_px;
    const growing_column = scope.frame != null and old_keys.len != new_keys.len;
    if (narrow_view or growing_column) {
        var end = @min(old_keys.len, new_keys.len);
        const first = std.mem.indexOfDiff(u64, old_keys[0..end], new_keys[0..end]) orelse return null;
        while (end > first and old_keys[end - 1] == new_keys[end - 1]) end -= 1;
        if (end - first <= local_limit_px) return .{ .bands = rows.compactInsertion(old_keys, new_keys, scroll_limit_px, bands) orelse return null, .before = old_keys, .after = new_keys };
    }
    const limits: rows.Limits = .{
        .scroll = scroll_limit_px,
        .replacement = 2 * local_limit_px,
        // Unchanged columns on the same rows are additional evidence of a
        // local overwrite, especially when repeating lines can match at a pitch.
        .narrow_edit = scope.span.width <= scope.pair.common().width / 2,
        .sample = &.{ .pair = scope.pair, .columns = scope.span },
    };
    const aligned = try rows.matchBands(allocator, old_keys, new_keys, limits, bands, filtered, workspace) orelse return null;
    rows.refineElements(old_keys, new_keys, limits, aligned);
    return .{ .bands = aligned, .before = old_keys, .after = new_keys };
}

fn compareSpan(allocator: Allocator, collector: *Collector, revealed: *std.ArrayList(value.Revealed), scope: columns.Scope, aligned: ?rows.Aligned, buffers: *CompareBuffers) !void {
    const before = scope.pair.before;
    const after = scope.pair.after;
    const left = scope.span.left;
    const width = scope.span.width;
    const common = scope.pair.common().height;
    // pruneMatched writes each band it returns: at most two gap bands before
    // each band, the band, and two gap bands after the last.
    const changes: []const rows.Band = if (aligned) |alignment|
        pruneMatched(scope, alignment, try value.reserveUnfilled(rows.Band, allocator, &buffers.changes, 3 * alignment.bands.len + 2))
    else
        &.{.{ .before = 0, .after = 0, .removed = common, .added = common }};

    const extension = scope.pair.canvas().height - common;
    var max_rows: usize = if (scope.frame != null and aligned == null) extension else 0;
    for (changes) |band| max_rows = @max(max_rows, band.removed, band.added);
    // Each band lies within at least one validated image, so its area fits the pixel cap.
    const scratch = try buffers.prepare(allocator, width * max_rows);
    const mask_cells = scratch.cells;
    const seeds = scratch.seeds;

    for (changes) |band| {
        const paired = @min(band.removed, band.added);
        var grouped = false;
        if (paired != 0) {
            const moved = band.before != band.after;
            const context: usize = if (moved) yiq.moved_coverage_radius else 0;
            const top = @min(context, band.before, band.after);
            const bottom = @min(context, before.height - band.before - paired, after.height - band.after - paired);
            const raster_rows = paired + top + bottom;
            const a: Raster = .{ .image = before, .left = left, .top = band.before - top, .width = width, .height = raster_rows };
            const b: Raster = .{ .image = after, .left = left, .top = band.after - top, .width = width, .height = raster_rows };
            if (yiq.writeMask(a, b, top, paired, mask_cells)) {
                const changed = mask_cells[0 .. width * paired];
                if (moved) yiq.clearMovedCoverage(a, b, top, changed);
                const cells: mask.Mask = .{ .cells = changed, .width = width };
                grouped = regions.group(collector, cells, seeds, .{ .left = left, .rows = .{ .paired = .{ .before = band.before, .after = band.after } } }) == .kept;
            }
            if (band.mode == .replacement) compareReplacement(collector, scope, band, if (grouped) .single_row else .unreported);
        }
        const old_tail = band.before + paired;
        const new_tail = band.after + paired;
        unpaired.collect(collector, scope, scratch, .{
            .side = .before,
            .y = old_tail,
            .count = band.removed - paired,
            .element = band.mode == .element,
            .opposite = new_tail,
            .background = if (band.mode == .regular and grouped and band.removed > paired)
                unpaired.sharedBackdrop(scope, band.before + band.removed, new_tail)
            else
                null,
        });
        if (band.mode == .revealed) {
            const count = band.added - paired;
            if (knownPaint(after, new_tail, count, scope.span)) continue;
            try unpaired.revealed(allocator, revealed, scope, scratch, .{
                .y = new_tail,
                .count = count,
                .background = after.row(band.mode.revealed),
                .gap_px = collector.merge_gap_px,
                .min_pixels = collector.min_pixels,
            });
            continue;
        }
        const background = switch (band.mode) {
            .regular => if (grouped and band.added > paired)
                unpaired.sharedBackdrop(scope, old_tail, band.after + band.added)
            else
                null,
            else => null,
        };
        unpaired.collect(collector, scope, scratch, .{ .side = .after, .y = new_tail, .count = band.added - paired, .background = background, .element = band.mode == .element });
    }
    if (aligned == null and extension != 0) {
        const tall = scope.pair.taller();
        if (scope.frame != null) {
            const short = scope.pair.get(tall.other());
            unpaired.collect(collector, scope, scratch, .{
                .side = tall,
                .y = common,
                .count = extension,
                .background = short.row(common - 1),
            });
        } else {
            const box = Box.fromPixels(scope.bounds.left, common, scope.bounds.width, extension);
            collector.addOn(tall, box);
        }
    }
}

// A uniform tail scrolled into view in paint already shown above it, such
// as page backdrop below the last card, brings nothing new into view. A
// tail of new paint is still compared against the band's backdrop row.
fn knownPaint(image: value.Image, first: usize, count: usize, bounds: columns.Span) bool {
    if (count == 0 or !columns.blankBand(image, first, count, bounds)) return false;
    const paint = image.rowSegment(first, bounds.left, bounds.width);
    for (0..first) |y| {
        if (pixel.sameRun(image.rowSegment(y, bounds.left, bounds.width), paint)) return true;
    }
    return false;
}

// Edge filtering can hide pieces of a replacement stroke. Recover the
// raw threshold bounds when no component survives or when the edit is
// confined to one row.
fn compareReplacement(collector: *Collector, scope: columns.Scope, band: rows.Band, evidence: enum { unreported, single_row }) void {
    std.debug.assert(band.removed == band.added);
    const rows_replaced = band.removed;
    const left = scope.span.left;
    const width = scope.span.width;
    // Equal-displacement anchors can include edited rows alongside the
    // replacement. Include enough context to recover a split component.
    const top = @min(replacement_context_rows, band.before, band.after);
    const bottom = @min(replacement_context_rows, scope.pair.before.height - band.before - rows_replaced, scope.pair.after.height - band.after - rows_replaced);
    const first_old = band.before - top;
    const first_new = band.after - top;
    const height = top + rows_replaced + bottom;
    var changed: value.PixelBounds = .empty;
    var pixels_changed: usize = 0;
    var inside = false;
    for (0..height) |y| {
        const before = scope.pair.before.rowSegment(first_old + y, left, width);
        const after = scope.pair.after.rowSegment(first_new + y, left, width);
        if (pixel.sameRun(before, after)) continue;
        for (before, after, 0..) |old, new, x| {
            if (!yiq.aboveThreshold(old, new, yiq.checkerboardIndex(scope.pair.before, left + x, first_old + y))) continue;
            inside = inside or (y >= top and y < top + rows_replaced);
            pixels_changed += 1;
            changed.includeRun(x, x + 1, y);
        }
    }
    if (!inside or !collector.supports(pixels_changed)) return;
    // Inside means at least one changed pixel was included.
    const found = changed.rect().?;
    // Edge filtering can leave a thin stroke split into several groups.
    if (evidence == .single_row and found.height != 1) return;
    collector.add(.{
        .before = Box.fromPixels(left + found.x, first_old + found.y, found.width, found.height),
        .after = Box.fromPixels(left + found.x, first_new + found.y, found.width, found.height),
    });
}

// Alignment pairs rows on equal keys alone, and keys can collide, so a key
// pairing is confirmed by its bytes before it counts as unchanged: a
// hash-matched band, a spacing run, and rows with equal keys between bands or
// an image edge, which the alignment pairs in order. A confirmed band is
// dropped. A spacing run that differs from its background row is compared as
// regular rows, and colliding gap rows as a regular band. A gap's rows are
// read both as paired in order and as paired at the same index, since
// assembleBands trims stationary footer rows from a band by pairing them at
// the same index.
fn pruneMatched(scope: columns.Scope, aligned: rows.Aligned, out: []rows.Band) []rows.Band {
    std.debug.assert(out.len > 3 * aligned.bands.len + 1);
    const before_height = scope.pair.before.height;
    const after_height = scope.pair.after.height;
    var len: usize = 0;
    for (aligned.bands, 0..) |band, index| {
        appendCollisions(scope, aligned, rows.gapBefore(aligned.bands, index, before_height, after_height), out, &len);
        appendCollisions(scope, aligned, rows.stationaryGap(aligned.bands, index, before_height, after_height), out, &len);
        var kept = band;
        switch (band.mode) {
            .hash_match => if (sameBandPixels(scope, band)) continue,
            .spacing => |background_y| {
                if (sameSpacing(scope, band, background_y)) continue;
                kept.mode = .regular;
            },
            else => {},
        }
        out[len] = kept;
        len += 1;
    }
    appendCollisions(scope, aligned, rows.gapBefore(aligned.bands, aligned.bands.len, before_height, after_height), out, &len);
    appendCollisions(scope, aligned, rows.stationaryGap(aligned.bands, aligned.bands.len, before_height, after_height), out, &len);
    return out[0..len];
}

// Appends one band over the paired rows of a gap whose keys are equal but
// whose bytes differ, if any are.
fn appendCollisions(scope: columns.Scope, aligned: rows.Aligned, gap: rows.Band, out: []rows.Band, len: *usize) void {
    var first: ?usize = null;
    var end: usize = 0;
    for (0..gap.removed) |row| {
        const pair: rows.Band = .{ .before = gap.before + row, .after = gap.after + row, .removed = 1, .added = 1 };
        if (aligned.before[pair.before] != aligned.after[pair.after] or sameBandPixels(scope, pair)) continue;
        if (first == null) first = row;
        end = row + 1;
    }
    const top = first orelse return;
    out[len.*] = .{ .before = gap.before + top, .after = gap.after + top, .removed = end - top, .added = end - top };
    len.* += 1;
}

fn sameSpacing(scope: columns.Scope, band: rows.Band, background_y: usize) bool {
    const side: value.Side = if (band.added != 0) .after else .before;
    const image = scope.pair.get(side);
    const first = if (side == .after) band.after else band.before;
    const background = image.rowSegment(background_y, scope.span.left, scope.span.width);
    for (first..first + band.removed + band.added) |y| {
        if (!pixel.sameRun(image.rowSegment(y, scope.span.left, scope.span.width), background)) return false;
    }
    return true;
}

fn sameBandPixels(scope: columns.Scope, band: rows.Band) bool {
    const left = scope.span.left;
    const width = scope.span.width;
    for (0..band.removed) |row| {
        const before = scope.pair.before.rowSegment(band.before + row, left, width);
        const after = scope.pair.after.rowSegment(band.after + row, left, width);
        if (!pixel.sameRun(before, after)) return false;
    }
    return true;
}

/// A scene for a row-key collision: images whose rows alignment pairs by key.
fn CollisionScene(comptime width: usize, comptime before_height: usize, comptime after_height: usize) type {
    return struct {
        before: [before_height][width]Pixel = @splat(@splat(backdrop)),
        after: [after_height][width]Pixel = @splat(@splat(backdrop)),
        keys: [before_height + after_height]u64 = undefined,

        const Self = @This();

        const backdrop: Pixel = .{ 255, 255, 255, 255 };
        const scroll_limit_px = 2;

        // Paints a row its own color, so its key is distinct.
        fn content(row: *[width]Pixel, id: u8) void {
            @memset(row[4 .. width - 4], .{ id, 90, 40, 255 });
        }

        fn pair(self: *const Self) value.Pair {
            return .{
                .before = .{ .width = width, .height = before_height, .pixels = std.mem.bytesAsSlice(Pixel, std.mem.asBytes(&self.before)) },
                .after = .{ .width = width, .height = after_height, .pixels = std.mem.bytesAsSlice(Pixel, std.mem.asBytes(&self.after)) },
            };
        }

        fn hashRows(self: *Self) void {
            const images = self.pair();
            rows.keys(images.before, 0, width, self.keys[0..before_height]);
            rows.keys(images.after, 0, width, self.keys[before_height..]);
        }

        // Inks after's rows from first to end without changing their keys, as
        // if each still hashed to its old key, and returns the inked box.
        fn collide(self: *Self, first: usize, end: usize) Box {
            for (self.after[first..end]) |*row| @memset(row[20..40], .{ 0, 0, 0, 255 });
            return Box.fromPixels(20, first, 20, end - first);
        }

        // Aligns by the stored keys and compares, and returns the after side
        // of each region found.
        fn compare(self: *Self, found: *[value.max_regions]Box) ![]const Box {
            const allocator = std.testing.allocator;
            const span: columns.Span = .{ .left = 0, .width = width };
            const scope: columns.Scope = .{ .pair = self.pair(), .span = span, .bounds = span };
            var bands: [before_height + after_height + 1]rows.Band = undefined;
            var filtered: [before_height + after_height]u64 = undefined;
            var workspace: rows.Workspace = .{};
            defer workspace.deinit(allocator);
            const before_keys = self.keys[0..before_height];
            const after_keys = self.keys[before_height..];
            var storage: [value.max_regions]regions.Candidate = undefined;
            var collector: Collector = .{ .boxes = &storage, .gap_px = 4, .merge_gap_px = 4, .max_gap_px = 20 };
            const aligned = (try alignKeys(allocator, scope, scroll_limit_px, collector.localLimit(), before_keys, after_keys, &bands, &filtered, &workspace)) orelse return error.NoAlignment;
            var buffers: CompareBuffers = .{};
            defer buffers.deinit(allocator);
            var revealed: std.ArrayList(value.Revealed) = .empty;
            defer revealed.deinit(allocator);
            try compareSpan(allocator, &collector, &revealed, scope, aligned, &buffers);
            const retained = collector.retain();
            var count: usize = 0;
            for (retained.buffer[0..retained.count]) |candidate| {
                found[count] = candidate.region.after orelse continue;
                count += 1;
            }
            return found[0..count];
        }
    };
}

fn expectFound(found: []const Box, inked: Box) !void {
    for (found) |box| {
        if (box.overlap(inked) > 0) return;
    }
    return error.CollisionHidden;
}

test "mask growth avoids having both sizes live on a remapping allocator" {
    const small_area = 11;
    const large_area = 31;
    var storage: [512]u8 align(@alignOf(u32)) = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&storage);
    var counting: std.testing.FailingAllocator = .init(fixed.allocator(), .{});
    const allocator = counting.allocator();
    var buffers: CompareBuffers = .{};
    {
        defer buffers.deinit(allocator);
        // Reserve the seeds first so the mask is eligible for in-place growth.
        _ = try value.reserveUnfilled(u32, allocator, &buffers.seeds, large_area);
        const small = try buffers.prepare(allocator, small_area);
        @memset(small.cells, .clear);
        const large = try buffers.prepare(allocator, large_area);
        try std.testing.expectEqual(large_area, large.cells.len);
        try std.testing.expectEqual(@as(usize, 0), counting.freed_bytes);
        // No frees occurred, so total allocated bytes is the peak live count.
        const peak = large_area * (@sizeOf(u32) + @sizeOf(mask.Cell));
        try std.testing.expectEqual(peak, counting.allocated_bytes);
    }
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
}

test "mask growth releases the old mask if remapping and allocation fail" {
    const small_area = 11;
    const large_area = 31;
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{
        .fail_index = 2,
        .resize_fail_index = 0,
    });
    const allocator = counting.allocator();
    var buffers: CompareBuffers = .{};
    defer buffers.deinit(allocator);
    _ = try buffers.prepare(allocator, small_area);
    try std.testing.expectError(error.OutOfMemory, buffers.prepare(allocator, large_area));
    try std.testing.expectEqual(@as(usize, 0), buffers.mask.len);
    try std.testing.expectEqual(small_area * @sizeOf(mask.Cell), counting.freed_bytes);
}

test "pruneMatched keeps a hash-matched band whose pixels differ" {
    var before_pixels = [_]Pixel{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    var after_pixels = before_pixels;
    after_pixels[1][0] = 7;
    const pair: value.Pair = .{
        .before = .{ .width = 1, .height = 2, .pixels = &before_pixels },
        .after = .{ .width = 1, .height = 2, .pixels = &after_pixels },
    };
    const span: columns.Span = .{ .left = 0, .width = 1 };
    const scope: columns.Scope = .{ .pair = pair, .span = span, .bounds = span };
    // Alignment marks a band a hash match on equal keys alone, so a collision
    // looks like this to pruneMatched.
    var bands = [_]rows.Band{
        .{ .before = 0, .after = 0, .removed = 1, .added = 1, .mode = .hash_match },
        .{ .before = 1, .after = 1, .removed = 1, .added = 1, .mode = .hash_match },
    };
    const keys = [_]u64{ 0, 1 };
    var out: [3 * bands.len + 2]rows.Band = undefined;
    const kept = pruneMatched(scope, .{ .bands = &bands, .before = &keys, .after = &keys }, &out);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqual(@as(usize, 1), kept[0].before);
}

test "a row the gap search pairs by key alone is compared by its bytes" {
    const Scene = CollisionScene(64, 64, 74);
    var scene: Scene = .{};
    // Content, a blank run, content; after inserts ten content rows above
    // the blank run, so the gap search pairs the blank rows by key.
    for (0..20) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    for (20..30) |y| Scene.content(&scene.after[y], @intCast(100 + y));
    for (30..64) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y + 10], @intCast(y));
    }
    scene.hashRows();
    const inked = scene.collide(33, 37);
    var found: [value.max_regions]Box = undefined;
    try expectFound(try scene.compare(&found), inked);
}

test "a stationary row between positional paint bands is compared by its bytes" {
    var scene: CollisionScene(64, 64, 64) = .{};
    // Two separate two-color overpaints on a blank page, with stationary
    // rows between them.
    for ([_]usize{ 10, 40 }) |top| {
        for (scene.after[top..][0..4]) |*row| {
            @memset(row[4..8], .{ 37, 99, 235, 255 });
            @memset(row[8..13], .{ 220, 38, 38, 255 });
        }
    }
    scene.hashRows();
    const inked = scene.collide(24, 28);
    var found: [value.max_regions]Box = undefined;
    try expectFound(try scene.compare(&found), inked);
}

test "a spacing run whose rows only share the background key is compared" {
    const Scene = CollisionScene(64, 60, 69);
    var scene: Scene = .{};
    // After inserts five content rows and four blank rows above a blank
    // run, so the gap search leaves the four blank rows as spacing.
    for (0..20) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    for (20..25) |y| Scene.content(&scene.after[y], @intCast(100 + y));
    for (26..60) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y + 9], @intCast(y));
    }
    scene.hashRows();
    const inked = scene.collide(31, 35);
    var found: [value.max_regions]Box = undefined;
    try expectFound(try scene.compare(&found), inked);
}

test "a stationary row a footer trim leaves unpaired is compared by its bytes" {
    const Scene = CollisionScene(64, 64, 64);
    var scene: Scene = .{};
    // After inserts ten rows below a header and deletes four rows below the
    // body, above a stationary footer. The blank rows between the body and
    // the footer stay put, so the footer trim leaves them in no band, and the
    // rows the gap pairs them with by order are the deleted ones.
    for (0..10) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    for (10..20) |y| Scene.content(&scene.after[y], @intCast(100 + y));
    for (10..34) |y| Scene.content(&scene.before[y], @intCast(y));
    for (10..30) |y| Scene.content(&scene.after[y + 10], @intCast(y));
    for (58..64) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    scene.hashRows();
    const inked = scene.collide(40, 44);
    var found: [value.max_regions]Box = undefined;
    try expectFound(try scene.compare(&found), inked);
}

test "a taller button excludes unchanged card borders on unpaired rows" {
    const allocator = std.testing.allocator;
    const width = 360;
    const height = 280;
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(width, height);
    defer before.deinit();
    const after = try canvas.Canvas.init(width, height);
    defer after.deinit();
    const border = canvas.inkShade(170, 4);
    const button: Pixel = .{ 37, 99, 235, 255 };
    for ([_]canvas.Canvas{ before, after }, [_]usize{ 0, 14 }) |image, growth| {
        image.fill(24, 20, 2, 146 + growth, border);
        image.fill(320, 20, 2, 146 + growth, border);
        image.fill(24, 20, 298, 2, border);
        image.fill(24, 164 + growth, 298, 2, border);
        image.line(48, 222, 48, 2, 28);
        image.fill(48, 107, 100 + growth, 26 + growth, button);
        image.line(60, 126, 114 + growth / 2, 4, 255);
        image.line(40, 305, 199 + growth, 5, 28);
        image.line(40, 300, 220 + growth, 6, 28);
    }
    const span: columns.Span = .{ .left = 24, .width = 298 };
    const scope: columns.Scope = .{ .pair = .{ .before = before.view, .after = after.view }, .span = span, .bounds = span };
    var storage: [value.max_regions]regions.Candidate = undefined;
    var collector: Collector = .{ .boxes = &storage, .gap_px = 4, .merge_gap_px = 4, .max_gap_px = 20 };
    var buffers: CompareBuffers = .{};
    defer buffers.deinit(allocator);
    var bands = [_]rows.Band{.{ .before = 107, .after = 107, .removed = 26, .added = 40 }};
    var revealed: std.ArrayList(value.Revealed) = .empty;
    defer revealed.deinit(allocator);
    var keys: [2 * height]u64 = undefined;
    rows.keys(scope.pair.before, span.left, span.width, keys[0..height]);
    rows.keys(scope.pair.after, span.left, span.width, keys[height..]);
    try compareSpan(allocator, &collector, &revealed, scope, .{ .bands = &bands, .before = keys[0..height], .after = keys[height..] }, &buffers);
    const retained = collector.retain();
    try std.testing.expectEqual(@as(usize, 1), retained.count);
    const region = retained.buffer[0].region;
    const old = region.before.?;
    const new = region.after.?;
    try std.testing.expect(new.bottom() > old.bottom());
    try std.testing.expect(new.x > 25 and new.right() < 320);
    try std.testing.expect(new.right() >= 162);
}

test {
    std.testing.refAllDecls(@This());
}
