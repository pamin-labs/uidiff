//! Compares a changed span's rows band by band.
const std = @import("std");
const value = @import("../../value.zig");
const detect = @import("../detect.zig");
const mask = @import("../mask.zig");
const pixel = @import("../pixel.zig");
const regions = @import("../regions.zig");
const rows = @import("../rows.zig");
const unpaired = @import("unpaired.zig");
const Allocator = std.mem.Allocator;
const Box = value.Box;
const Collector = regions.Collector;
const Workspace = @import("workspace.zig").Workspace;
const Pixel = value.Pixel;
const Raster = detect.Raster;
const Limits = @import("../scope.zig").Limits;
const Scope = @import("../scope.zig").Scope;

/// Rows on each side of a replacement that may hold part of a split edit.
const replacement_context_rows = 4;
/// The merging gap of a test scene at scale 1.
const test_gap_px = 4;
/// The gap of a test scene at which every box on a side merges.
const test_max_gap_px = 20;
/// The limits of a test scene at scale 1 with a `test_gap_px` merging gap,
/// for the span unit's tests that build a Scope by hand.
pub const test_limits: Limits = .{
    .scroll_px = regions.scrollLimit(.one, std.math.inf(f64)),
    .local_px = regions.localLimit(test_gap_px, test_max_gap_px),
};

/// Compares the scope's rows band by band: each paired band by its pixels,
/// each unpaired run against the gap it is aligned to, and, without an
/// alignment, the rows past the shorter image. Null compares rows by position.
/// Asserts an alignment's key slices hold one key per row of each image.
pub fn compareSpan(allocator: Allocator, collector: *Collector, revealed: *std.ArrayList(value.Revealed), scope: Scope, aligned: ?rows.Aligned, workspace: *Workspace) Allocator.Error!void {
    const before = scope.pair.before;
    var after = scope.pair.after;
    if (aligned) |alignment| {
        std.debug.assert(alignment.keys.before.len == before.height);
        std.debug.assert(alignment.keys.after.len == after.height);
    }
    const left = scope.span.x;
    const width = scope.span.width;
    const common = scope.pair.common().height;
    // pruneMatched writes each band it returns: at most two gap bands before
    // each band, the band, and two gap bands after the last.
    const changes: []const rows.Band = if (aligned) |alignment|
        pruneMatched(scope, alignment, try workspace.reserveChanges(allocator, 3 * alignment.bands.len + 2))
    else
        &.{.{ .before = 0, .after = 0, .removed = common, .inserted = common }};

    const extension = scope.pair.canvas().height - common;
    var max_rows: usize = if (scope.part == .group and aligned == null) extension else 0;
    for (changes) |band| max_rows = @max(max_rows, band.removed, band.inserted);
    // Each band lies within at least one validated image, so its area fits the pixel cap.
    const scratch = try workspace.prepare(allocator, width * max_rows);
    const mask_cells = scratch.cells;
    const seeds = scratch.seeds;

    for (changes) |band| {
        const paired = band.paired();
        var grouped = false;
        if (paired != 0) {
            const moved = band.before != band.after;
            const context: usize = if (moved) detect.moved_coverage_radius_px else 0;
            const top, const bottom = bandContext(scope.pair, band, paired, context);
            const raster_rows = paired + top + bottom;
            const before_raster: Raster = .{ .image = before, .x = left, .y = band.before - top, .width = width, .height = raster_rows };
            const after_raster: Raster = .{ .image = after, .x = left, .y = band.after - top, .width = width, .height = raster_rows };
            if (detect.writeMask(before_raster, after_raster, top, paired, mask_cells)) {
                const changed = mask_cells[0 .. width * paired];
                if (moved) detect.clearMovedCoverage(before_raster, after_raster, top, changed);
                const cells: mask.Mask = .{ .cells = changed, .width = width };
                grouped = regions.group(collector, cells, seeds, .{ .left = left, .rows = .{ .paired = .{ .before = band.before, .after = band.after } } }) == .kept;
            }
            if (band.mode == .replacement) if (findReplacement(collector, scope, band)) |found| {
                // Edge filtering can leave a thin stroke split into several
                // groups. A kept component leaves only a one-row edit unfound.
                // findReplacement sets both boxes from whole pixels, so the
                // height compares exactly.
                if (!grouped or found.before.?.height == 1) collector.add(found);
            };
        }
        const before_tail = band.before + paired;
        const after_tail = band.after + paired;
        unpaired.collect(collector, scope, scratch, .{
            .side = .{ .before = after_tail },
            .y = before_tail,
            .height = band.removed - paired,
            .against = unpairedAgainst(scope, band, grouped, .before),
        });
        if (band.mode == .revealed) {
            const count = band.inserted - paired;
            if (knownPaint(after, after_tail, count, scope.span)) continue;
            try unpaired.revealed(allocator, revealed, scope, scratch, .{
                .y = after_tail,
                .height = count,
                .background = after.row(band.mode.revealed),
                .merge_gap_rows = collector.merge_gap_px,
                .min_pixels = collector.min_pixels,
            });
            continue;
        }
        unpaired.collect(collector, scope, scratch, .{
            .side = .after,
            .y = after_tail,
            .height = band.inserted - paired,
            .against = unpairedAgainst(scope, band, grouped, .after),
        });
    }
    if (aligned == null and extension != 0) {
        const taller_side = scope.pair.taller();
        switch (scope.part) {
            .group => {
                const shorter = scope.pair.get(taller_side.other());
                unpaired.collect(collector, scope, scratch, .{
                    .side = switch (taller_side) {
                        .before => .{ .before = null },
                        .after => .after,
                    },
                    .y = common,
                    .height = extension,
                    .against = .{ .backdrop = shorter.row(common - 1) },
                });
            },
            .whole => collector.addSide(taller_side, Box.fromPixels(scope.lane.x, common, scope.lane.width, extension)),
        }
    }
}

// A uniform tail scrolled into view in paint already shown above it, such
// as page backdrop below the last card, brings nothing new into view. A
// tail of new paint is still compared against the band's backdrop row.
fn knownPaint(image: value.Image, y: usize, height: usize, bounds: value.ColumnRange) bool {
    if (height == 0 or !pixel.blankBand(image, y, height, bounds)) return false;
    const paint = image.rowRun(y, bounds);
    for (0..y) |row_y| {
        if (value.sameRun(image.rowRun(row_y, bounds), paint)) return true;
    }
    return false;
}

// What a band's unpaired rows on `side` are compared against. When a
// regular band's paired rows kept a component, its unpaired rows may share a
// card edge with the other image.
fn unpairedAgainst(scope: Scope, band: rows.Band, grouped: bool, side: value.Side) unpaired.Against {
    const paired = band.paired();
    return switch (band.mode) {
        .element => .element,
        .regular => if (!grouped) .plain else switch (side) {
            .before => if (band.removed > paired) unpaired.sharedBackdrop(scope, band.rows(.before).end(), band.after + paired) else .plain,
            .after => if (band.inserted > paired) unpaired.sharedBackdrop(scope, band.before + paired, band.rows(.after).end()) else .plain,
        },
        .hash_match, .replacement, .spacing, .revealed => .plain,
    };
}

// Edge filtering can hide pieces of a replacement stroke. Finds the raw
// threshold bounds of the band's changed pixels on both sides, when the
// band's own rows change and enough pixels change to be reported.
fn findReplacement(collector: *const Collector, scope: Scope, band: rows.Band) ?value.Region {
    std.debug.assert(band.removed == band.inserted);
    const rows_replaced = band.removed;
    const left = scope.span.x;
    // Equal-displacement anchors can include edited rows alongside the
    // replacement. Include enough context to recover a split component.
    const top, const bottom = bandContext(scope.pair, band, rows_replaced, replacement_context_rows);
    const first_before = band.before - top;
    const first_after = band.after - top;
    const height = top + rows_replaced + bottom;
    var changed: value.PixelBounds = .empty;
    var pixels_changed: usize = 0;
    var inside = false;
    for (0..height) |y| {
        const before = scope.pair.before.rowRun(first_before + y, scope.span);
        const after = scope.pair.after.rowRun(first_after + y, scope.span);
        if (value.sameRun(before, after)) continue;
        for (before, after, 0..) |old, new, x| {
            if (!detect.aboveThreshold(old, new, detect.checkerboardIndex(scope.pair.before, left + x, first_before + y))) continue;
            inside = inside or (y >= top and y < top + rows_replaced);
            pixels_changed += 1;
            changed.includeRun(x, x + 1, y);
        }
    }
    if (!inside or !collector.supports(pixels_changed)) return null;
    // Inside means at least one changed pixel was included.
    const placement: regions.Placement = .{ .left = left, .rows = .{ .paired = .{ .before = first_before, .after = first_after } } };
    return placement.place(changed.rect().?);
}

// Alignment pairs rows on equal keys alone, and keys can collide, so a key
// pairing is confirmed by its bytes before it counts as unchanged: a
// hash-matched band, a spacing run, and rows with equal keys between bands or
// an image edge, which the alignment pairs in order. A confirmed band is
// dropped. A spacing run that differs from its background row is compared as
// regular rows, and colliding gap rows as a regular band. A gap's rows are
// read both as paired in order and as paired at the same index, since
// buildBands trims stationary footer rows from a band by pairing them at
// the same index.
fn pruneMatched(scope: Scope, aligned: rows.Aligned, out: []rows.Band) []rows.Band {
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
            .regular, .replacement, .element, .revealed => {},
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
fn appendCollisions(scope: Scope, aligned: rows.Aligned, gap: rows.Band, out: []rows.Band, len: *usize) void {
    var maybe_first: ?usize = null;
    var end: usize = 0;
    for (0..gap.removed) |row| {
        const row_band: rows.Band = .{ .before = gap.before + row, .after = gap.after + row, .removed = 1, .inserted = 1 };
        if (aligned.keys.before[row_band.before] != aligned.keys.after[row_band.after] or sameBandPixels(scope, row_band)) continue;
        if (maybe_first == null) maybe_first = row;
        end = row + 1;
    }
    const first = maybe_first orelse return;
    out[len.*] = .{ .before = gap.before + first, .after = gap.after + first, .removed = end - first, .inserted = end - first };
    len.* += 1;
}

// The rows read above and below a band's first `paired` rows: at most
// `context` on each, as far as both images reach.
fn bandContext(pair: value.Pair, band: rows.Band, paired: usize, context: usize) struct { usize, usize } {
    const top = @min(context, band.before, band.after);
    const bottom = @min(context, pair.before.height - band.before - paired, pair.after.height - band.after - paired);
    return .{ top, bottom };
}

fn sameSpacing(scope: Scope, band: rows.Band, background_y: usize) bool {
    const side = band.surplusSide();
    const image = scope.pair.get(side);
    const spacing = band.rows(side);
    return pixel.sameRows(image, spacing.y, spacing.height, scope.span, image.rowRun(background_y, scope.span));
}

fn sameBandPixels(scope: Scope, band: rows.Band) bool {
    for (0..band.removed) |row| {
        const before = scope.pair.before.rowRun(band.before + row, scope.span);
        const after = scope.pair.after.rowRun(band.after + row, scope.span);
        if (!value.sameRun(before, after)) return false;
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
            rows.keys(images.before, .{ .x = 0, .width = width }, self.keys[0..before_height]);
            rows.keys(images.after, .{ .x = 0, .width = width }, self.keys[before_height..]);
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
            return self.compareOn(.after, found);
        }

        // Aligns by the stored keys and compares, and returns the given side
        // of each region found.
        fn compareOn(self: *Self, side: value.Side, found: *[value.max_regions]Box) ![]const Box {
            const allocator = std.testing.allocator;
            const span: value.ColumnRange = .{ .x = 0, .width = width };
            const scope: Scope = .{ .pair = self.pair(), .span = span, .limits = test_limits, .lane = span, .part = .whole };
            var bands: [before_height + after_height + 1]rows.Band = undefined;
            var filtered: [before_height + after_height]u64 = undefined;
            var alignment: rows.Workspace = .{};
            defer alignment.deinit(allocator);
            const before_keys = self.keys[0..before_height];
            const after_keys = self.keys[before_height..];
            var storage: [value.max_regions]regions.Candidate = undefined;
            var collector = testCollector(&storage, scope.pair);
            const aligned = (try rows.alignKeys(allocator, scope, .{ .before = before_keys, .after = after_keys }, &bands, &filtered, &alignment)) orelse return error.NoAlignment;
            var workspace: Workspace = .{};
            defer workspace.deinit(allocator);
            var revealed: std.ArrayList(value.Revealed) = .empty;
            defer revealed.deinit(allocator);
            try compareSpan(allocator, &collector, &revealed, scope, aligned, &workspace);
            const retained = collector.retain();
            var count: usize = 0;
            for (retained.buffer[0..retained.count]) |candidate| {
                found[count] = candidate.region.boxOn(side) orelse continue;
                count += 1;
            }
            return found[0..count];
        }
    };
}

// A collector over a test scene's images at its merging gaps.
fn testCollector(storage: []regions.Candidate, pair: value.Pair) Collector {
    return .init(storage, pair.before.size(), pair.after.size(), test_gap_px, test_max_gap_px);
}

fn expectFound(found: []const Box, inked: Box) !void {
    for (found) |box| {
        if (box.overlap(inked) > 0) return;
    }
    return error.CollisionHidden;
}

test "pruneMatched keeps a hash-matched band whose pixels differ" {
    var before_pixels = [_]Pixel{ .{ 1, 2, 3, 255 }, .{ 4, 5, 6, 255 } };
    var after_pixels = before_pixels;
    after_pixels[1][0] = 7;
    const pair: value.Pair = .{
        .before = .{ .width = 1, .height = 2, .pixels = &before_pixels },
        .after = .{ .width = 1, .height = 2, .pixels = &after_pixels },
    };
    const span: value.ColumnRange = .{ .x = 0, .width = 1 };
    const scope: Scope = .{ .pair = pair, .span = span, .limits = test_limits, .lane = span, .part = .whole };
    // Alignment marks a band a hash match on equal keys alone, so a collision
    // looks like this to pruneMatched.
    var bands = [_]rows.Band{
        .{ .before = 0, .after = 0, .removed = 1, .inserted = 1, .mode = .hash_match },
        .{ .before = 1, .after = 1, .removed = 1, .inserted = 1, .mode = .hash_match },
    };
    const keys = [_]u64{ 0, 1 };
    var out: [3 * bands.len + 2]rows.Band = undefined;
    const kept = pruneMatched(scope, .{ .bands = &bands, .keys = .{ .before = &keys, .after = &keys } }, &out);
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

test "rows a footer trim drops are compared by their bytes, not their keys" {
    const Scene = CollisionScene(64, 64, 64);
    var scene: Scene = .{};
    // The footer-trim scene with two content rows deleted between blank rows
    // that the trim also drops. Those blank rows are inked after hashing, so
    // their keys still match the blank rows they would have landed on.
    for (0..10) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    for (10..20) |y| Scene.content(&scene.after[y], @intCast(100 + y));
    for (10..30) |y| Scene.content(&scene.before[y], @intCast(y));
    for (32..34) |y| Scene.content(&scene.before[y], @intCast(y));
    for (10..30) |y| Scene.content(&scene.after[y + 10], @intCast(y));
    for (58..64) |y| {
        Scene.content(&scene.before[y], @intCast(y));
        Scene.content(&scene.after[y], @intCast(y));
    }
    scene.hashRows();
    for ([_]usize{ 30, 34 }) |first| {
        for (scene.before[first..][0..2]) |*row| @memset(row[20..40], .{ 0, 0, 0, 255 });
    }
    var found: [value.max_regions]Box = undefined;
    const boxes = try scene.compareOn(.before, &found);
    try expectFound(boxes, Box.fromPixels(20, 30, 20, 2));
    try expectFound(boxes, Box.fromPixels(20, 34, 20, 2));
}

test "a taller button excludes unchanged card borders on unpaired rows" {
    const allocator = std.testing.allocator;
    const width = 360;
    const height = 280;
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    var before = try canvas.Canvas.init(width, height);
    defer before.deinit();
    var after = try canvas.Canvas.init(width, height);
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
        image.line(60, 126, 114 + @divFloor(growth, 2), 4, 255);
        image.line(40, 305, 199 + growth, 5, 28);
        image.line(40, 300, 220 + growth, 6, 28);
    }
    const span: value.ColumnRange = .{ .x = 24, .width = 298 };
    const scope: Scope = .{ .pair = .{ .before = before.view, .after = after.view }, .span = span, .limits = test_limits, .lane = span, .part = .whole };
    var storage: [value.max_regions]regions.Candidate = undefined;
    var collector = testCollector(&storage, scope.pair);
    var workspace: Workspace = .{};
    defer workspace.deinit(allocator);
    var bands = [_]rows.Band{.{ .before = 107, .after = 107, .removed = 26, .inserted = 40 }};
    var revealed: std.ArrayList(value.Revealed) = .empty;
    defer revealed.deinit(allocator);
    var keys: [2 * height]u64 = undefined;
    rows.keys(scope.pair.before, span, keys[0..height]);
    rows.keys(scope.pair.after, span, keys[height..]);
    try compareSpan(allocator, &collector, &revealed, scope, .{ .bands = &bands, .keys = .{ .before = keys[0..height], .after = keys[height..] } }, &workspace);
    const retained = collector.retain();
    try std.testing.expectEqual(@as(usize, 1), retained.count);
    const region = retained.buffer[0].region;
    const before_box = region.before.?;
    const after_box = region.after.?;
    try std.testing.expect(after_box.bottom() > before_box.bottom());
    try std.testing.expect(after_box.x > 25 and after_box.right() < 320);
    try std.testing.expect(after_box.right() >= 162);
}

test {
    std.testing.refAllDecls(@This());
}
