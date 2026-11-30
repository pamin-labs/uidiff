//! Collects and classifies the change regions produced by comparison.

const std = @import("std");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const candidate = @import("regions/candidate.zig");
const fill = @import("regions/fill.zig");
const swaps = @import("regions/rules/swaps.zig");
const tabs = @import("regions/rules/tabs.zig");
const card_grid = @import("regions/rules/card_grid.zig");
const overlay = @import("regions/rules/overlay.zig");
const margin = @import("regions/rules/margin.zig");
const corners = @import("regions/rules/corners.zig");
const logical = @import("regions/rules/logical.zig");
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
/// Seeds the flood fill keeps at once (4 bytes each); more are found again by
/// rescanning their rows, so memory stays fixed however large the mask.
pub const max_fill_seeds = fill.max_fill_seeds;
/// The largest shift, in device pixels, treated as a short scroll.
pub const scrollLimit = moves.scrollLimit;
/// The largest row span, in device pixels, a local edit replaces.
pub const localLimit = @import("regions/collector.zig").localLimit;
/// Adds eight-connected components to the collector. Sparse components can
/// reach the reporting minimum together. Asserts seeds is not empty.
pub const group = fill.group;
/// Reports the full extent of one aligned inserted or removed row band.
pub const groupElement = fill.groupElement;
/// Resolves collected evidence into owned, numbered regions and updates the retained moves.
pub fn resolve(allocator: Allocator, collector: *Collector, movement: *std.ArrayList(value.Move), pair: value.Pair, scale: value.Scale, scroll_limit_px: usize) Allocator.Error![]value.Region {
    const retained = collector.retain();
    const storage = retained.buffer;
    var count = retained.count;
    if (swaps.mergeSwap(storage[0..count], movement.items, pair, scale)) |len| {
        count = len;
        movement.clearRetainingCapacity();
    }
    if (count > 1) count = corners.mergeCorners(storage[0..count], pair, scale);
    if (count > 1) count = logical.mergeLogical(storage[0..count], pair, scale, movement.items);
    count = tabs.mergeTabSelection(storage[0..count], pair, scale);
    if (movement.items.len == 0) card_grid.pairCardGrid(storage[0..count], pair, scale);
    if (count == 1 and movement.items.len == 0 and storage.len > 1) {
        if (margin.shadeMarginEdit(storage[0].region, pair, scale)) |mark| {
            // This smaller edit has independent evidence inside the shaded
            // extent. It must bypass the normal nearby-box merger.
            storage[1] = mark;
            count = 2;
        }
    }
    const out = try allocator.alloc(value.Region, count);
    for (out, storage[0..count]) |*region, box| region.* = box.region;
    if (movement.items.len != 0) movement.shrinkRetainingCapacity(moves.keepMoves(movement.items, out, scale, scroll_limit_px));
    moves.trimBlankTails(movement.items, pair, scale);
    if (out.len == 1 and movement.items.len == 0) overlay.classifyOverlay(&out[0], pair, scale);
    ordering.finish(out, pair.before.size(), pair.after.size(), scale);
    return out;
}

test {
    std.testing.refAllDecls(@This());
}
