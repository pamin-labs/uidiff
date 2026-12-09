//! Flood-fills a band's change mask into connected components and adds
//! their boxes to the collector.

const std = @import("std");
const mask = @import("../mask.zig");
const Cell = mask.Cell;
const Mask = mask.Mask;
const candidate = @import("candidate.zig");
const Collector = @import("collector.zig").Collector;
const min_region_pixels = @import("collector.zig").min_region_pixels;
const value = @import("../../value.zig");
const Box = value.Box;
const Region = value.Region;

/// Whether a band's mask contributed pixels and met the reporting minimum.
const GroupResult = enum { empty, sparse, kept };

/// Where a band's mask sits in device pixels: its first column, and its first
/// row on each side that shows it.
pub const Placement = struct {
    left: usize,
    rows: union(enum) { paired: struct { before: usize, after: usize }, before: usize, after: usize },

    /// Translates an extent found in the mask to device pixels on each side.
    pub fn place(self: Placement, found: value.PixelRect) Region {
        const box = Box.fromPixels(self.left + found.x, found.y, found.width, found.height);
        return switch (self.rows) {
            .paired => |rows| .{ .before = translated(box, rows.before), .after = translated(box, rows.after) },
            .before => |y| .{ .before = translated(box, y) },
            .after => |y| .{ .after = translated(box, y) },
        };
    }

    fn stationary(self: Placement) bool {
        return switch (self.rows) {
            .paired => |rows| rows.before == rows.after,
            .before, .after => false,
        };
    }
};

/// Inclusive endpoints of a row or column interval in the fill.
const InclusiveSpan = struct { first: usize, last: usize };

/// A scanline flood fill whose seed stack is bounded. Queued pixels are
/// marked in the mask, so a seed that does not fit is found again by
/// rescanning the rows it was dropped from.
const Fill = struct {
    mask: Mask,
    seeds: []u32,
    len: usize = 0,
    /// Rows holding queued pixels that did not fit in seeds.
    pending: ?InclusiveSpan = null,

    fn push(self: *Fill, index: usize) void {
        self.mask.cells[index] = .queued;
        if (self.len < self.seeds.len) {
            // The mask is bounded by max_pixels, so every index fits u32.
            self.seeds[self.len] = @intCast(index);
            self.len += 1;
            return;
        }
        const y = @divFloor(index, self.mask.width);
        self.pending = widen(self.pending, .{ .first = y, .last = y });
    }

    fn pop(self: *Fill) ?usize {
        if (self.len == 0) self.refill();
        if (self.len == 0) return null;
        self.len -= 1;
        return self.seeds[self.len];
    }

    fn refill(self: *Fill) void {
        const range = self.pending orelse return;
        self.pending = null;
        const width = self.mask.width;
        for (range.first..range.last + 1) |y| {
            for (self.mask.cells[y * width ..][0..width], y * width..) |cell, index| {
                if (cell != .queued) continue;
                if (self.len == self.seeds.len) {
                    self.pending = .{ .first = y, .last = range.last };
                    return;
                }
                self.seeds[self.len] = @intCast(index);
                self.len += 1;
            }
        }
    }

    /// Clears the run holding index and queues the runs touching it above and
    /// below. Returns the run's columns, or null when it was already cleared.
    fn run(self: *Fill, index: usize) ?InclusiveSpan {
        const cells = self.mask.cells;
        if (cells[index] == .clear) return null;
        const width = self.mask.width;
        const row = index - index % width;
        var first = index - row;
        var end = first + 1;
        while (first > 0 and cells[row + first - 1] != .clear) first -= 1;
        while (end < width and cells[row + end] != .clear) end += 1;
        @memset(cells[row + first .. row + end], .clear);
        const left = first -| 1;
        const right = @min(end + 1, width);
        if (row > 0) self.queueRuns(row - width, left, right);
        if (row + width < cells.len) self.queueRuns(row + width, left, right);
        return .{ .first = first, .last = end - 1 };
    }

    fn queueRuns(self: *Fill, row: usize, first: usize, end: usize) void {
        var in_run = false;
        for (row + first..row + end) |i| {
            const state = self.mask.cells[i];
            if (state == .changed and !in_run) self.push(i);
            in_run = state != .clear;
        }
    }
};

/// Seeds the flood fill keeps at once (4 bytes each); more are found again by
/// rescanning their rows, so memory stays fixed however large the mask.
pub const max_seeds = 64 * 1024;

/// Adds eight-connected components to the collector. Sparse components can
/// reach the reporting minimum together. Asserts seeds is not empty.
pub fn group(collector: *Collector, change_mask: Mask, seeds: []u32, at: Placement) GroupResult {
    std.debug.assert(seeds.len > 0);
    if (at.stationary()) discardUnsupported(change_mask, collector.min_pixels);
    var result: GroupResult = .empty;
    var fill: Fill = .{ .mask = change_mask, .seeds = seeds };
    var changed: mask.Cells = .{ .cells = change_mask.cells, .state = .changed };
    // Between fills a cell is zero or changed, never queued.
    while (changed.next()) |start| {
        fill.push(start);
        var count: usize = 0;
        var extent: value.PixelBounds = .empty;
        while (fill.pop()) |index| {
            const columns = fill.run(index) orelse continue;
            count += columns.last + 1 - columns.first;
            extent.includeRun(columns.first, columns.last + 1, @divFloor(index, change_mask.width));
        }
        // The start cell is changed, so its run is included.
        if (collector.addPixels(at.place(extent.rect().?), count)) {
            result = .kept;
        } else if (result == .empty) {
            result = .sparse;
        }
    }
    return result;
}

/// Reports the full extent of one aligned inserted or removed row band.
pub fn groupElement(collector: *Collector, change_mask: Mask, at: Placement) bool {
    const found = mask.extent(change_mask, collector.min_pixels) orelse return false;
    collector.add(at.place(found));
    return true;
}

fn discardUnsupported(change_mask: Mask, minimum: usize) void {
    std.debug.assert(minimum > 0);
    std.debug.assert(minimum <= min_region_pixels);
    var unsupported: mask.Cells = .{ .cells = change_mask.cells, .state = .needs_support };
    while (unsupported.next()) |index| {
        var seen: [min_region_pixels]usize = undefined;
        seen[0] = index;
        var len: usize = 1;
        var read: usize = 0;
        var supported = len >= minimum;
        while (read < len and !supported) : (read += 1) {
            const cell = seen[read];
            const x = cell % change_mask.width;
            const adjacent = [_]?usize{
                if (x > 0) cell - 1 else null,
                if (x + 1 < change_mask.width) cell + 1 else null,
                if (cell >= change_mask.width) cell - change_mask.width else null,
                if (cell + change_mask.width < change_mask.cells.len) cell + change_mask.width else null,
            };
            for (adjacent) |maybe_neighbor| {
                const neighbor = maybe_neighbor orelse continue;
                const state = change_mask.cells[neighbor];
                if (state == .changed) {
                    supported = true;
                    break;
                }
                if (state != .needs_support or std.mem.findScalar(usize, seen[0..len], neighbor) != null) continue;
                seen[len] = neighbor;
                len += 1;
                if (len == minimum) {
                    supported = true;
                    break;
                }
            }
        }
        for (seen[0..len]) |cell| change_mask.cells[cell] = if (supported) .changed else .clear;
    }
}

fn widen(range: ?InclusiveSpan, more: InclusiveSpan) InclusiveSpan {
    const known = range orelse return more;
    return .{ .first = @min(known.first, more.first), .last = @max(known.last, more.last) };
}

fn translated(box: Box, top: usize) Box {
    var adjusted = box;
    adjusted.y += @floatFromInt(top);
    return adjusted;
}

test "a serpentine larger than the seed stack is one component" {
    // Every other row is a full bar joined to the next at alternating ends,
    // so one fill queues many runs at once.
    const width = 9;
    const height = 9;
    var cells: [width * height]Cell = @splat(.clear);
    for (0..height) |y| {
        if (y % 2 == 0) {
            @memset(cells[y * width ..][0..width], .changed);
        } else for (0..width) |x| {
            if (x % 2 == 0) cells[y * width + x] = .changed;
        }
    }
    var storage: [4]candidate.Candidate = undefined;
    const size: value.Size = .{ .width = width, .height = height };
    var collector: Collector = .init(&storage, .initFill(size), 0, width);
    var seeds: [2]u32 = undefined;
    try std.testing.expectEqual(GroupResult.kept, group(&collector, .{ .cells = &cells, .width = width }, &seeds, .{ .left = 3, .rows = .{ .before = 5 } }));
    try std.testing.expectEqual(@as(usize, 1), collector.count);
    try std.testing.expectEqual(@as(?Box, Box.fromPixels(3, 5, width, height)), collector.boxes[0].region.before);
    try std.testing.expectEqual(@as(?Box, null), collector.boxes[0].region.after);
    for (cells) |cell| try std.testing.expectEqual(Cell.clear, cell);
}

test "band placement translates only the sides present in the mask" {
    const found: value.PixelRect = .{ .x = 4, .y = 2, .width = 5, .height = 3 };
    const cases = [_]struct { placement: Placement, before: ?Box, after: ?Box }{
        .{ .placement = .{ .left = 0, .rows = .{ .before = 7 } }, .before = Box.fromPixels(4, 9, 5, 3), .after = null },
        .{ .placement = .{ .left = 0, .rows = .{ .after = 9 } }, .before = null, .after = Box.fromPixels(4, 11, 5, 3) },
        .{ .placement = .{ .left = 0, .rows = .{ .paired = .{ .before = 7, .after = 9 } } }, .before = Box.fromPixels(4, 9, 5, 3), .after = Box.fromPixels(4, 11, 5, 3) },
    };
    for (cases) |item| {
        const region = item.placement.place(found);
        try std.testing.expectEqual(item.before, region.before);
        try std.testing.expectEqual(item.after, region.after);
    }
}

test {
    std.testing.refAllDecls(@This());
}
