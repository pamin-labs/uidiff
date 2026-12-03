//! Assertions for comparison scenarios.
const std = @import("std");
const uidiff = @import("uidiff");
const canvas = @import("uidiff_test_canvas");
const Canvas = canvas.Painters(uidiff.Image).Canvas;

const CompareCheckError = uidiff.CompareError || error{TestExpectedEqual};

/// Checks that a reported region of the requested kind covers a test point.
pub fn hasRegion(found: []const uidiff.Region, side: uidiff.Side, x: usize, y: usize, kind: ?uidiff.Kind) bool {
    return regionAt(found, side, x, y, kind) != null;
}

/// Returns the box on the given side of the first reported region of the
/// requested kind that covers a test point.
pub fn regionAt(found: []const uidiff.Region, side: uidiff.Side, x: usize, y: usize, kind: ?uidiff.Kind) ?uidiff.Box {
    const px: f64 = @floatFromInt(x);
    const py: f64 = @floatFromInt(y);
    for (found) |region| {
        if (kind != null and kind != region.kind()) continue;
        const box = region.boxOn(side) orelse continue;
        if (box.x <= px and box.right() > px and box.y <= py and box.bottom() > py) return box;
    }
    return null;
}

/// Adds the normal report padding to an expected test box.
pub fn paddedBox(x: usize, y: usize, width: usize, height: usize) uidiff.Box {
    const region_padding = uidiff.region_padding;
    return uidiff.Box.fromPixels(x - region_padding, y - region_padding, width + 2 * region_padding, height + 2 * region_padding);
}

/// Checks region geometry, and so kind, and report numbering in order.
pub fn checkRegions(actual: []const uidiff.Region, expected: []const uidiff.Region) error{TestExpectedEqual}!void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected, 1..) |got, want, number| {
        try std.testing.expectEqual(want.before, got.before);
        try std.testing.expectEqual(want.after, got.after);
        try std.testing.expectEqual(number, got.number);
    }
}

/// Compares two procedural canvases at the supplied scale.
pub fn compareCanvases(before: Canvas, after: Canvas, scale: uidiff.Scale) uidiff.CompareError!uidiff.Comparison {
    return uidiff.compare(std.testing.allocator, .{ .before = before.view, .after = after.view }, .{ .scale = scale });
}

/// Checks all reported regions against the expected boxes.
pub fn check(before: Canvas, after: Canvas, scale: uidiff.Scale, expected: []const uidiff.Region) CompareCheckError!void {
    var actual = try compareCanvases(before, after, scale);
    defer actual.deinit(std.testing.allocator);
    try checkRegions(actual.regions, expected);
}

/// Checks the reported regions and the revealed content against the
/// expected findings. Moves are not checked.
pub fn checkFindings(before: Canvas, after: Canvas, scale: uidiff.Scale, expected: uidiff.Findings) CompareCheckError!void {
    var actual = try compareCanvases(before, after, scale);
    defer actual.deinit(std.testing.allocator);
    try checkRegions(actual.regions, expected.regions);
    try std.testing.expectEqualSlices(uidiff.Revealed, expected.revealed, actual.revealed);
}

/// Checks an insertion and its matching deletion when reversed.
pub fn checkInsertion(before: Canvas, after: Canvas, expected: uidiff.Box) CompareCheckError!void {
    try check(before, after, .one, &.{.{ .after = expected }});
    try check(after, before, .one, &.{.{ .before = expected }});
}

/// Checks the number of reported regions.
pub fn count(before: Canvas, after: Canvas, expected: usize) CompareCheckError!void {
    var actual = try compareCanvases(before, after, .one);
    defer actual.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected, actual.regions.len);
}

test {
    std.testing.refAllDecls(@This());
}
