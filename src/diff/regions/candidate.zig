//! Pending regions and operations on the candidate list.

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

/// Merges two candidates and removes the second from the active slice. Out
/// of line because inlining measured larger on the x86_64 targets with Zig
/// 0.17.1; see PR #111.
pub noinline fn merge(boxes: []Candidate, count: usize, i: usize, j: usize) usize {
    unite(&boxes[i].region, boxes[j].region);
    return remove(boxes, count, j);
}

/// Removes a candidate from the active slice, keeping the others' order, and
/// returns the new count.
pub fn remove(boxes: []Candidate, count: usize, index: usize) usize {
    std.mem.copyForwards(Candidate, boxes[index .. count - 1], boxes[index + 1 .. count]);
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

test "removing a candidate keeps the others in order" {
    var boxes = [_]Candidate{
        .{ .region = .{}, .pixels = 10 },
        .{ .region = .{}, .pixels = 11 },
        .{ .region = .{}, .pixels = 12 },
        .{ .region = .{}, .pixels = 13 },
    };
    var count = remove(&boxes, boxes.len, 1);
    try std.testing.expectEqual(@as(usize, 3), count);
    for ([_]usize{ 10, 12, 13 }, boxes[0..count]) |pixels, kept| try std.testing.expectEqual(pixels, kept.pixels);
    count = remove(&boxes, count, count - 1);
    try std.testing.expectEqual(@as(usize, 2), count);
    for ([_]usize{ 10, 12 }, boxes[0..count]) |pixels, kept| try std.testing.expectEqual(pixels, kept.pixels);
}

test {
    std.testing.refAllDecls(@This());
}
