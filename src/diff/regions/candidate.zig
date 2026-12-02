//! Pending deltas and operations on the candidate list.

const std = @import("std");
const value = @import("../../value.zig");
const Box = value.Box;
const Region = value.Region;

/// A pending region and the number of changed pixels supporting it.
pub const Candidate = struct { region: Region, pixels: usize };

/// Initial merging distance in CSS pixels.
pub const merge_gap = value.CssPx.init(12);

/// Space added around each reported box, in CSS pixels.
pub const padding = value.CssPx.init(4);

/// Merges two candidates and removes the second from the active slice.
pub fn merge(boxes: []Candidate, count: usize, i: usize, j: usize) usize {
    unite(&boxes[i].region, boxes[j].region);
    std.mem.copyForwards(Candidate, boxes[j .. count - 1], boxes[j + 1 .. count]);
    return count - 1;
}

/// Grows the target region to enclose the source region on each side.
pub fn unite(target: *Region, source: Region) void {
    target.before = Box.unite(target.before, source.before);
    target.after = Box.unite(target.after, source.after);
}

/// Replaces the candidates with one two-sided box.
pub fn collapse(boxes: []Candidate, cover: Box) usize {
    boxes[0].region = .{ .before = cover, .after = cover };
    return 1;
}

/// Copies stationary candidate bounds into caller-owned storage.
pub fn stationaryBoxes(boxes: []const Candidate, storage: *[value.max_regions]Box) ?[]Box {
    if (boxes.len > storage.len) return null;
    const result = storage[0..boxes.len];
    for (boxes, result) |candidate, *box| box.* = stationaryBox(candidate.region) orelse return null;
    return result;
}

/// Returns the box when its bounds are the same on both sides.
pub fn stationaryBox(region: Region) ?Box {
    const before = region.before orelse return null;
    const after = region.after orelse return null;
    return if (std.meta.eql(before, after)) before else null;
}

test {
    std.testing.refAllDecls(@This());
}
