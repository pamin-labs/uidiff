//! Accumulates candidate boxes and merges those within the merging distance.

const std = @import("std");
const candidate = @import("candidate.zig");
const value = @import("../../value.zig");
const Size = value.Size;
const Sizes = value.Sizes;
const Box = value.Box;
const Region = value.Region;

/// How absorb joins boxes of different kinds, which differ in the sides they
/// hold.
const Kinds = enum {
    /// Joined within at most half the gap, so a nearby edit of another kind
    /// stays its own region.
    apart,
    /// Joined within the gap boxes of one kind join within: the whole gap,
    /// or at most evidence_gap_px when either box has fewer than min_pixels
    /// changed pixels. expand and the last pass at the widest gap make room
    /// this way.
    across,
};

/// Accumulates nearby boxes in caller-provided scratch space.
pub const Collector = struct {
    boxes: []candidate.Candidate,
    count: usize = 0,
    /// Current merging distance in device pixels.
    gap_px: f64,
    /// The merging distance collection started at, in whole device pixels;
    /// expand never changes it, so rules that read it do not depend on how
    /// many regions came first.
    merge_gap_px: usize,
    /// The gap at which every box on a side merges.
    max_gap_px: f64,
    /// Minimum changed pixels in a merged region, from minPixels.
    min_pixels: usize,

    /// Initializes collection over caller-owned storage and validated image
    /// dimensions. Asserts storage is not empty and gap_px is not negative
    /// and at most max_gap_px, which the caller clamps to the validated image
    /// dimensions.
    pub fn init(storage: []candidate.Candidate, sizes: Sizes, gap_px: f64, max_gap_px: f64) Collector {
        std.debug.assert(storage.len > 0);
        std.debug.assert(gap_px >= 0);
        std.debug.assert(gap_px <= max_gap_px);
        return .{ .boxes = storage, .gap_px = gap_px, .merge_gap_px = wholeGap(gap_px), .max_gap_px = max_gap_px, .min_pixels = minPixels(sizes) };
    }

    /// Returns scratch capacity for the two validated image sizes at the
    /// merging distance collection starts at, the gap_px init takes. Asserts
    /// neither size is empty and gap_px is not negative.
    pub fn capacity(sizes: Sizes, gap_px: f64) usize {
        const before = sizes.get(.before);
        const after = sizes.get(.after);
        std.debug.assert(before.width > 0);
        std.debug.assert(before.height > 0);
        std.debug.assert(after.width > 0);
        std.debug.assert(after.height > 0);
        const whole_gap_px = wholeGap(gap_px);
        return @min(max_pending_regions, cells(before, whole_gap_px) + cells(after, whole_gap_px));
    }

    /// Keeps a region established by geometry rather than by the pixel mask.
    pub fn add(self: *Collector, region: Region) void {
        _ = self.addPixels(region, self.min_pixels);
    }

    /// Adds a box present exclusively on one side of the comparison.
    pub fn addSide(self: *Collector, side: value.Side, box: Box) void {
        self.add(switch (side) {
            .before => .{ .before = box },
            .after => .{ .after = box },
        });
    }

    /// Reports whether changed pixels meet the collection threshold.
    pub fn supports(self: Collector, count: usize) bool {
        return count >= self.min_pixels;
    }

    /// Compacts the candidates and lends their storage to the resolution pass.
    pub fn retain(self: *Collector) struct { buffer: []candidate.Candidate, count: usize } {
        self.growGap();
        return .{ .buffer = self.boxes, .count = self.count };
    }

    /// Adds a region supported by the given changed pixels; returns whether it
    /// is stored and meets the reporting minimum.
    pub fn addPixels(self: *Collector, region: Region, pixels: usize) bool {
        var box = self.absorb(.apart, .{ .region = region, .pixels = @min(pixels, self.min_pixels) });
        if (self.count == self.boxes.len) self.discardSparse();
        while (self.count == self.boxes.len) {
            const widest = self.gap_px >= self.max_gap_px;
            self.expand();
            box = self.absorb(.apart, box);
            // At the widest gap, stored boxes of different kinds that share no
            // side can still fill the storage, and no further pass would make
            // room. Stored boxes are never sparse, so a box that is not sparse
            // joins one of them across kinds, as expand does. A sparse box that
            // still finds no room is dropped, as growGap would drop it.
            if (widest and self.count == self.boxes.len) {
                box = self.absorb(.across, box);
                if (self.count == self.boxes.len) {
                    std.debug.assert(box.pixels < self.min_pixels);
                    return false;
                }
            }
        }
        self.boxes[self.count] = box;
        self.count += 1;
        return box.pixels >= self.min_pixels;
    }

    /// Merges nearby evidence, discards noise, and bounds the output count.
    fn growGap(self: *Collector) void {
        self.discardSparse();
        while (self.count > value.max_regions) self.expand();
    }

    fn discardSparse(self: *Collector) void {
        var kept: usize = 0;
        for (self.boxes[0..self.count]) |box| {
            if (box.pixels < self.min_pixels) continue;
            self.boxes[kept] = box;
            kept += 1;
        }
        self.count = kept;
    }

    fn cells(size: Size, gap_px: usize) usize {
        // Two boxes on the same side cannot survive in the same grid cell.
        // gap_px + 1 is at least one, so each division is defined.
        return @divCeil(size.width, gap_px + 1) * @divCeil(size.height, gap_px + 1);
    }

    fn absorb(self: *Collector, comptime kinds: Kinds, incoming: candidate.Candidate) candidate.Candidate {
        var box = incoming;
        var i: usize = 0;
        while (i < self.count) {
            const other = self.boxes[i];
            // Sparse evidence may join across one empty device pixel. The
            // larger reporting gap is for regions that already have evidence.
            const same_kind = box.region.kind() == other.region.kind();
            const supported_gap = if (box.pixels < self.min_pixels or other.pixels < self.min_pixels) @min(self.gap_px, evidence_gap_px) else self.gap_px;
            const gap_px = if (!same_kind and kinds == .apart) @min(supported_gap, self.gap_px / 2) else supported_gap;
            if (nearby(box.region.before, other.region.before, gap_px) or nearby(box.region.after, other.region.after, gap_px)) {
                candidate.unite(&box.region, other.region);
                box.pixels = @min(self.min_pixels, box.pixels + other.pixels);
                self.count = candidate.remove(self.boxes, self.count, i);
                i = 0;
            } else i += 1;
        }
        return box;
    }

    fn expand(self: *Collector) void {
        // The maximum spans either image. At that gap all boxes sharing a
        // side merge, leaving at most one box per side.
        self.gap_px = if (self.gap_px < 0.5) std.math.frexp(self.gap_px).significand else @min(self.gap_px * 2, self.max_gap_px);
        const input = self.boxes[0..self.count];
        self.count = 0;
        for (input) |region| {
            const box = self.absorb(.across, region);
            self.boxes[self.count] = box;
            self.count += 1;
        }
    }
};

/// Merged regions with fewer changed pixels are ignored as noise, except in a
/// comparison where either image holds at most `single_pixel_area` pixels,
/// which keeps regions of one changed pixel (minPixels).
pub const min_region_pixels = 4;

const single_pixel_area = 1024;

const evidence_gap_px = 1;

// Bound the initial list and its quadratic merge work on highly fragmented images.
const max_pending_regions = 4096;

/// The tallest run of rows, in whole device pixels, a local edit replaces: twice
/// the merging distance collection starts at, clamped to max_gap_px, the gap
/// at which every box on a side merges. Asserts gap_px is not negative and
/// at most max_gap_px, which the caller clamps to the validated image
/// dimensions, so the result fits.
pub fn localLimit(gap_px: f64, max_gap_px: f64) usize {
    std.debug.assert(gap_px >= 0);
    std.debug.assert(gap_px <= max_gap_px);
    return @intFromFloat(@min(max_gap_px, 2 * gap_px));
}

// The merging distance in whole device pixels, truncated, as the capacity
// grid and merge_gap_px both read it.
fn wholeGap(gap_px: f64) usize {
    std.debug.assert(gap_px >= 0);
    return @intFromFloat(gap_px);
}

// Faint specks and weak edges cannot gain evidence just by touching
// diagonally. Keep the original cardinal support before joining corners.
// The component minimum is one for small captures.
fn minPixels(sizes: Sizes) usize {
    const before = sizes.get(.before);
    const after = sizes.get(.after);
    const smallest = @min(before.width * before.height, after.width * after.height);
    return if (smallest <= single_pixel_area) 1 else min_region_pixels;
}

fn nearby(a: ?Box, b: ?Box, gap_px: f64) bool {
    const box_a = a orelse return false;
    const box_b = b orelse return false;
    return value.overlapAlong(.column, box_a, box_b) >= -gap_px and value.overlapAlong(.row, box_a, box_b) >= -gap_px;
}

test "a gap between an insertion and a recolor separates their boxes" {
    var boxes: [4]candidate.Candidate = undefined;
    const size: Size = .{ .width = single_pixel_area + 1, .height = 1 };
    var collector: Collector = .init(&boxes, .initFill(size), @floatFromInt(candidate.merge_gap.length()), 100);
    const insertion = Box.fromPixels(10, 10, 30, 10);
    const recolor = Box.fromPixels(12, 32, 26, 5);
    collector.add(.{ .after = insertion });
    collector.add(.{ .before = recolor, .after = recolor });
    collector.growGap();
    try std.testing.expectEqual(@as(usize, 2), collector.count);
}

test "a full pending buffer expands and accepts another distinct box" {
    var storage: [max_pending_regions]candidate.Candidate = undefined;
    const size: Size = .{ .width = single_pixel_area + 1, .height = 1 };
    var collector: Collector = .init(&storage, .initFill(size), @floatFromInt(candidate.merge_gap.length()), 65_536);
    for (0..storage.len + 1) |i| collector.add(.{ .after = Box.fromPixels(i * 15, 0, 1, 1) });
    collector.growGap();
    try std.testing.expectEqual(@as(usize, 1), collector.count);
    try std.testing.expectEqual(@as(f64, 61_441), collector.boxes[0].region.after.?.width);
}

test "a full buffer of one-sided boxes takes a paired box at the widest gap" {
    var storage: [2]candidate.Candidate = undefined;
    const size: Size = .{ .width = single_pixel_area, .height = 1 };
    var collector: Collector = .init(&storage, .initFill(size), 12, 13);
    collector.add(.{ .before = Box.fromPixels(0, 0, 2, 2) });
    collector.add(.{ .after = Box.fromPixels(11, 0, 2, 2) });
    collector.add(.{ .before = Box.fromPixels(0, 11, 2, 2), .after = Box.fromPixels(0, 11, 2, 2) });
    // The paired box shares a side with each one-sided box and joins both.
    try std.testing.expectEqual(@as(usize, 1), collector.count);
    try std.testing.expectEqualDeep(Box.fromPixels(0, 0, 13, 13), collector.boxes[0].region.after.?);
}

test "a full buffer of one-sided boxes drops a sparse paired box at the widest gap" {
    var storage: [2]candidate.Candidate = undefined;
    const size: Size = .{ .width = single_pixel_area + 1, .height = 1 };
    var collector: Collector = .init(&storage, .initFill(size), 12, 13);
    collector.add(.{ .before = Box.fromPixels(0, 0, 2, 2) });
    collector.add(.{ .after = Box.fromPixels(11, 0, 2, 2) });
    try std.testing.expect(!collector.addPixels(.{ .before = Box.fromPixels(0, 11, 2, 2), .after = Box.fromPixels(0, 11, 2, 2) }, 1));
    try std.testing.expectEqual(@as(usize, 2), collector.count);
}

test "an image smaller than the noise minimum keeps single-pixel changes" {
    try std.testing.expectEqual(@as(usize, 1), minPixels(.init(.{ .before = .{ .width = 1, .height = 1 }, .after = .{ .width = 64, .height = 64 } })));
    try std.testing.expectEqual(@as(usize, min_region_pixels), minPixels(.initFill(.{ .width = 33, .height = 33 })));
}

test {
    std.testing.refAllDecls(@This());
}
