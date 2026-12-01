//! Compares rows aligned to a gap and suppresses unchanged background.
const std = @import("std");
const value = @import("../../value.zig");
const mask = @import("../mask.zig");
const cards = @import("../cards.zig");
const columns = @import("../columns.zig");
const detect = @import("../detect.zig");
const pixel = @import("../pixel.zig");
const regions = @import("../regions.zig");
const Box = value.Box;
const Collector = regions.Collector;
const Image = value.Image;
const Pixel = value.Pixel;
const Raster = detect.Raster;
const Limits = @import("../scope.zig").Limits;
const Scope = @import("../scope.zig").Scope;

/// What rows aligned to a gap are compared against.
pub const Against = union(enum) {
    /// Against their margin, or the row above them when it repeats below.
    plain,
    /// Against a row both images show; rows that differ from it are reported
    /// only by their changed pixels.
    backdrop: []const Pixel,
    /// As one element: its enclosing card, else its one component, else as
    /// plain rows.
    element,
};

/// Rows one side has and the other does not.
pub const Rows = struct {
    side: value.Side,
    y: usize,
    height: usize,
    against: Against = .plain,
    /// For removed rows, the after-side row where their gap lands.
    opposite: ?usize = null,
};

/// The rows scrolled into view that `revealed` bounds, and its limits.
pub const RevealedRows = struct {
    /// First row on the after side.
    y: usize,
    /// Rows scrolled into view.
    height: usize,
    /// The backdrop row the paint is compared against.
    background: []const Pixel,
    /// More consecutive backdrop rows than this end a block.
    gap_px: usize,
    /// Fewest differing pixels a block needs to be listed.
    min_pixels: usize,
};

const min_bar_rows = 2;
/// The limits of a test scene at scale 1 with a 4 px merging gap, for tests
/// that build a Scope by hand.
const test_limits: Limits = .{
    .scroll_px = regions.scrollLimit(.one, std.math.inf(f64)),
    .local_px = regions.localLimit(4, 20),
};

/// Collects changes for rows aligned to a gap.
pub fn collect(collector: *Collector, scope: Scope, scratch: mask.Scratch, rows: Rows) void {
    if (rows.height == 0) return;
    const source = scope.pair.get(rows.side);
    const left = scope.span.x;
    const width = scope.span.width;
    const y = rows.y;
    if (rows.against == .element) {
        if (cards.enclosingCard(source, scope.span, scope.lane, y, cards.CardSearch.motion(scope.span, rows.height))) |card| {
            const box = Box.fromPixels(card.x, card.y, card.width, card.height);
            collector.addSide(rows.side, box);
            return;
        }
    }
    const a: Raster = .{ .image = source, .x = left, .y = y, .width = width, .height = rows.height };
    var b = a.marginBackdrop();
    switch (rows.against) {
        .backdrop => |row| b = a.rowBackdrop(row),
        .plain, .element => if (y > 0 and y + rows.height < source.height) {
            const above = source.rowRun(y - 1, scope.span);
            const below = source.rowRun(y + rows.height, scope.span);
            const last = source.rowRun(y + rows.height - 1, scope.span);
            if (pixel.sameRun(above, below) or
                (rows.against == .element and pixel.sameRun(above, last)))
            {
                b = a.rowBackdrop(source.row(y - 1));
            }
        },
    }
    const mask_cells = scratch.cells[0 .. width * rows.height];
    const at: regions.Placement = .{
        .left = left,
        .rows = if (rows.side == .before) .{ .before = y } else .{ .after = y },
    };
    if (detect.writeMask(a, b, 0, rows.height, mask_cells)) {
        const cells: mask.Mask = .{ .cells = mask_cells, .width = width };
        if (rows.against == .element) {
            if (regions.groupElement(collector, cells, at)) return;
        } else if (regions.group(collector, cells, scratch.seeds, at) != .empty) return;
    }
    if (rows.against == .backdrop) return;
    const scope_bounds = scope.bounds();
    const blank = columns.blankBand(source, y, rows.height, scope_bounds);
    // An empty band that changes layout spans its column.
    const bounds = if (blank) scope_bounds else scope.span;
    if (rows.side == .before) if (rows.opposite) |opposite| {
        // Unchanged columns outside the reported span can contain unrelated
        // paint. Test the same columns that the fallback would report.
        if ((blank or (bounds.width != scope_bounds.width and columns.blankBand(source, y, rows.height, bounds))) and
            unchangedBlank(scope, bounds, y, opposite, rows.height)) return;
    };
    const box = Box.fromPixels(bounds.x, y, bounds.width, rows.height);
    collector.addSide(rows.side, box);
}

/// In rows scrolled into view on the after side, appends one box per block
/// of paint that differs from the backdrop row. Blocks are separated by more
/// than `gap_px` backdrop rows, and a block with fewer than `min_pixels`
/// differing pixels is left out.
pub fn revealed(allocator: std.mem.Allocator, list: *std.ArrayList(value.Revealed), scope: Scope, scratch: mask.Scratch, rows: RevealedRows) std.mem.Allocator.Error!void {
    const y = rows.y;
    const count = rows.height;
    if (count == 0) return;
    const width = scope.span.width;
    const a: Raster = .{ .image = scope.pair.after, .x = scope.span.x, .y = y, .width = width, .height = count };
    const cells = scratch.cells[0 .. width * count];
    if (!detect.writeMask(a, a.rowBackdrop(rows.background), 0, count, cells)) return;
    var top: usize = 0;
    while (top < count) {
        while (top < count and clearRow(cells, width, top)) top += 1;
        if (top == count) break;
        var bottom = top;
        var clear: usize = 0;
        for (top..count) |row| {
            if (!clearRow(cells, width, row)) {
                bottom = row + 1;
                clear = 0;
            } else {
                clear += 1;
                if (clear > rows.gap_px) break;
            }
        }
        const block: mask.Mask = .{ .cells = cells[top * width .. bottom * width], .width = width };
        if (mask.extent(block, rows.min_pixels)) |found| {
            try list.append(allocator, .{ .after = .{ .x = scope.span.x + found.x, .y = y + top + found.y, .width = found.width, .height = found.height } });
        }
        top = bottom;
    }
}

/// A resized edit can leave an unpaired tail against an unchanged background.
/// Compares the tail against that background's row when the paint matches
/// across both images, including any vertical border, else as plain rows.
pub fn sharedBackdrop(scope: Scope, before_y: usize, after_y: usize) Against {
    if (before_y >= scope.pair.before.height or after_y >= scope.pair.after.height) return .plain;
    const span = scope.span;
    const after_row = scope.pair.after.rowRun(after_y, span);
    // The ordinary gap comparison already handles flat paint. Reuse a row
    // across the edit when both sides of the span show the same card edge.
    const edge = after_row[0];
    const fill = after_row[after_row.len / 2];
    if (value.samePixel(edge, fill) or !value.samePixel(edge, after_row[after_row.len - 1])) return .plain;
    var border: usize = 1;
    while (value.samePixel(edge, after_row[border])) : (border += 1) {}
    for (after_row[after_row.len - border ..]) |p| if (!value.samePixel(p, edge)) return .plain;
    for (after_row[border .. after_row.len - border]) |p| if (!value.samePixel(p, fill)) return .plain;
    if (!pixel.sameRun(scope.pair.before.rowRun(before_y, span), after_row)) return .plain;
    return .{ .backdrop = scope.pair.after.row(after_y) };
}

fn clearRow(cells: []const mask.Cell, width: usize, y: usize) bool {
    return mask.nextCell(cells[y * width ..][0..width], 0, .changed) == null;
}

fn unchangedBlank(scope: Scope, bounds: value.ColumnRange, y: usize, opposite: usize, height: usize) bool {
    if (opposite >= scope.pair.after.height) return true;
    const expected = scope.pair.before.rowRun(y, bounds);
    var end = y + height;
    while (end < scope.pair.before.height and pixel.sameRun(scope.pair.before.rowRun(end, bounds), expected)) end += 1;
    if (end == scope.pair.before.height) return hasEqualRun(expected, scope.pair.after, bounds, y, opposite, height);
    if (end == y + height and fixedLowerEdge(scope, bounds, expected, y, end)) return true;

    var first = y;
    while (first > 0 and pixel.sameRun(scope.pair.before.rowRun(first - 1, bounds), expected)) first -= 1;
    return interiorBlank(scope.pair.after, bounds, expected, first, end, opposite -| (y - first)) or
        fixedUpperBar(scope, bounds, expected, first);
}

fn fixedLowerEdge(scope: Scope, bounds: value.ColumnRange, paint: []const Pixel, y: usize, end: usize) bool {
    return end < scope.pair.after.height and
        pixel.sameRun(scope.pair.before.rowRun(end, bounds), scope.pair.after.rowRun(end, bounds)) and
        hasEqualRun(paint, scope.pair.after, bounds, y, y, end - y);
}

fn interiorBlank(after: Image, bounds: value.ColumnRange, paint: []const Pixel, first: usize, end: usize, opposite: usize) bool {
    // Matching only the unpaired portion could hide space actually removed
    // between two lines of content. Match the whole interior run.
    return hasEqualRun(paint, after, bounds, first, opposite, end - first);
}

fn fixedUpperBar(scope: Scope, bounds: value.ColumnRange, paint: []const Pixel, first: usize) bool {
    if (first < min_bar_rows or first >= scope.pair.after.height or
        !pixel.sameRun(paint, scope.pair.after.rowRun(first, bounds)) or
        !columns.blankBand(scope.pair.before, first - min_bar_rows, min_bar_rows, bounds)) return false;
    // A viewport bar reaches the top. Check its paint at both margins so
    // icons and lettering can interrupt the interior of the bar.
    const left = bounds.x;
    const right = left + bounds.width - 1;
    const bar = scope.pair.before.row(first - 1)[left];
    for (0..first) |y| {
        const before_row = scope.pair.before.row(y);
        const after_row = scope.pair.after.row(y);
        if (!value.samePixel(before_row[left], bar) or !value.samePixel(before_row[right], bar) or
            !value.samePixel(after_row[left], bar) or !value.samePixel(after_row[right], bar)) return false;
    }
    return true;
}

fn hasEqualRun(expected: []const Pixel, image: Image, bounds: value.ColumnRange, y: usize, opposite: usize, needed: usize) bool {
    const start = @min(y, opposite);
    const end = @min(image.height, @max(y, opposite) + needed);
    var run: usize = 0;
    for (start..end) |row| {
        const paint = image.rowRun(row, bounds);
        run = if (pixel.sameRun(expected, paint)) run + 1 else 0;
        if (run == needed) return true;
    }
    return false;
}

test "an interior blank run is ignored only if the layout retains its length" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(64, 80);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 80);
    defer after.deinit();
    const ink = canvas.inkShade(32, 4);
    before.fill(10, 15, 24, 5, ink);
    before.fill(10, 32, 30, 5, ink);
    after.fill(10, 20, 24, 5, ink);
    after.fill(10, 37, 30, 5, ink);
    const span: value.ColumnRange = .{ .x = 0, .width = 64 };
    const scope: Scope = .{ .pair = .{ .before = before.view, .after = after.view }, .span = span, .limits = test_limits, .lane = span, .part = .whole };
    try std.testing.expect(unchangedBlank(scope, span, 20, 25, 8));
    after.fill(10, 31, 30, 6, ink);
    try std.testing.expect(!unchangedBlank(scope, span, 20, 25, 8));
}

test "blank space above a fixed input bar does not inherit unrelated sidebar paint" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(144, 180);
    defer before.deinit();
    const after = try canvas.Canvas.init(144, 180);
    defer after.deinit();
    before.fill(28, 60, 90, 10, canvas.inkShade(32, 4));
    after.fill(28, 80, 90, 10, canvas.inkShade(32, 4));
    for ([_]canvas.Canvas{ before, after }) |image| {
        image.fill(0, 30, 18, 130, canvas.inkShade(96, 4));
        image.fill(20, 130, 110, 20, canvas.inkShade(190, 4));
        image.line(30, 112, 135, 0, 32);
    }
    const scope: Scope = .{ .pair = .{ .before = before.view, .after = after.view }, .span = .{ .x = 24, .width = 96 }, .limits = test_limits, .lane = .{ .x = 0, .width = 144 }, .part = .whole };
    var boxes: [2]regions.Candidate = undefined;
    var collector: Collector = .{ .boxes = &boxes, .gap_px = 0, .merge_gap_px = 0, .max_gap_px = 144 };
    var mask_cells: [96 * 20]mask.Cell = undefined;
    var seeds: [20]u32 = undefined;
    collect(&collector, scope, .{ .cells = &mask_cells, .seeds = &seeds }, .{ .side = .before, .y = 110, .height = 20, .opposite = 130 });
    try std.testing.expectEqual(@as(usize, 0), collector.len);
}

test "an equal unpaired bottom margin does not produce a removal" {
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    for ([_]Pixel{ @splat(255), .{ 18, 18, 22, 255 } }) |color| {
        const before = try canvas.Canvas.init(64, 40);
        defer before.deinit();
        const after = try canvas.Canvas.init(64, 50);
        defer after.deinit();
        @memset(before.pixels, color);
        @memset(after.pixels, .{ 96, 67, 77, 255 });
        after.fill(0, 36, 64, 6, color);
        const scope: Scope = .{
            .pair = .{ .before = before.view, .after = after.view },
            .span = .{ .x = 0, .width = 64 },
            .limits = test_limits,
            .lane = .{ .x = 0, .width = 64 },
            .part = .whole,
        };
        var boxes: [2]regions.Candidate = undefined;
        var collector: Collector = .{ .boxes = &boxes, .gap_px = 0, .merge_gap_px = 0, .max_gap_px = 64 };
        var mask_cells: [64 * 6]mask.Cell = undefined;
        var seeds: [6]u32 = undefined;
        const margin: Rows = .{ .side = .before, .y = 34, .height = 6, .opposite = 44 };
        collect(&collector, scope, .{ .cells = &mask_cells, .seeds = &seeds }, margin);
        try std.testing.expectEqual(@as(usize, 0), collector.len);
        @memset(after.pixels, .{ 96, 67, 77, 255 });
        collect(&collector, scope, .{ .cells = &mask_cells, .seeds = &seeds }, margin);
        try std.testing.expectEqual(@as(usize, 1), collector.len);
    }
}

test {
    std.testing.refAllDecls(@This());
}
