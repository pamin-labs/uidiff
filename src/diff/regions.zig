//! Collects and classifies the change regions produced by comparison.

const std = @import("std");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const candidate = @import("regions/candidate.zig");
const fill = @import("regions/fill.zig");
const rules = @import("regions/rules.zig");
const ordering = @import("regions/ordering.zig");
const moves = @import("regions/moves.zig");

/// A pending region and the number of changed pixels supporting it.
pub const Candidate = candidate.Candidate;
/// Accumulates nearby boxes in caller-provided scratch space.
pub const Collector = @import("regions/collector.zig").Collector;
/// Where a band's mask sits in device pixels: its first column, and its first
/// row on each side that shows it.
pub const Placement = fill.Placement;
/// Initial merging distance in CSS pixels.
pub const merge_gap = candidate.merge_gap;
/// Space added around each reported box, in CSS pixels.
pub const padding = candidate.padding;
/// Fewest changed pixels a merged region needs, unless either image is at
/// most the collector's single-pixel area.
pub const min_region_pixels = @import("regions/collector.zig").min_region_pixels;
/// Seeds the flood fill keeps at once (4 bytes each); more are found again by
/// rescanning their rows, so memory stays fixed however large the mask.
pub const max_fill_seeds = fill.max_seeds;
/// The largest shift, in device pixels, treated as a short scroll.
pub const scrollLimit = moves.scrollLimit;
/// The tallest run of rows, in device pixels, a local edit replaces.
pub const localLimit = @import("regions/collector.zig").localLimit;
/// Adds eight-connected components to the collector. Sparse components can
/// reach the reporting minimum together. Asserts seeds is not empty.
pub const group = fill.group;
/// Reports the full extent of one aligned inserted or removed row band.
pub const groupElement = fill.groupElement;
/// Resolves collected evidence into owned, numbered regions and updates the retained moves.
pub fn resolve(allocator: Allocator, collector: *Collector, movement: *std.ArrayList(value.Move), pair: value.Pair, scale: value.Scale, scroll_px: usize) Allocator.Error![]value.Region {
    const retained = collector.retain();
    const storage = retained.buffer;
    var pass = rules.Pass.init(pair, scale, movement.items, collector.min_pixels);
    const count = rules.apply(&pass, storage, retained.count);
    // A rule that explains the retained moves clears them.
    if (pass.moves.len == 0) movement.clearRetainingCapacity();
    const out = try allocator.alloc(value.Region, count);
    for (out, storage[0..count]) |*region, box| region.* = box.region;
    if (movement.items.len != 0) movement.shrinkRetainingCapacity(moves.keepMoves(movement.items, out, scale, pass.padding_px, scroll_px));
    moves.trimBlankTails(movement.items, pair, scale);
    if (out.len == 1 and movement.items.len == 0) rules.classifyOverlay(&out[0], pair, scale);
    ordering.number(out, pair.before.size(), pair.after.size(), pass.padding_px);
    return out;
}

test {
    std.testing.refAllDecls(@This());
}
