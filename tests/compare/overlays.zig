//! End-to-end overlay classification and preservation of nearby edits.

const std = @import("std");
const uidiff = @import("uidiff");
const uidiff_testing = @import("uidiff_testing");
const expect = uidiff_testing.expect;
const canvas = uidiff_testing.canvas;
const Kind = uidiff.Kind;

/// A point inside the toast's dark inner panel, which paintToast paints.
const toast_body_x = 110;
const toast_body_y = 75;

fn dimmedPage() !struct { canvas.Canvas, canvas.Canvas } {
    var before = try canvas.Canvas.init(192, 160);
    errdefer before.deinit();
    const after = try canvas.Canvas.init(192, 160);
    before.fill(0, 0, 50, 160, canvas.inkShade(192, 4));
    before.fill(50, 0, 142, 42, canvas.inkShade(220, 4));
    for (before.pixels, after.pixels) |ink, *shade| {
        shade.* = .{ @divFloor(ink[0], 2), @divFloor(ink[1], 2), @divFloor(ink[2], 2), 255 };
    }
    return .{ before, after };
}

/// Paints a toast on page: a light outer panel of shade outer_ink around a
/// dark inner one.
fn paintToast(page: canvas.Canvas, outer_ink: u8) void {
    page.fill(22, 50, 196, 46, canvas.inkShade(outer_ink, 4));
    page.fill(28, 54, 184, 32, canvas.inkShade(36, 4));
}

fn hasSeparateMark(found: []const uidiff.Region, x: usize, y: usize, body_x: usize, body_y: usize) bool {
    if (!expect.hasRegion(found, .after, body_x, body_y, null)) return false;
    for (found, 0..) |_, index| {
        const mark = found[index..][0..1];
        if (expect.hasRegion(mark, .before, x, y, null) and expect.hasRegion(mark, .after, x, y, null) and
            !expect.hasRegion(mark, .after, body_x, body_y, null)) return true;
    }
    return false;
}

test "a dimmed viewport with a new opaque center pane is an inserted overlay" {
    var before, var after = try dimmedPage();
    defer before.deinit();
    defer after.deinit();
    var dimmed = try expect.compareCanvases(before, after, .one);
    defer dimmed.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.changed, dimmed.regions[0].kind());
    after.fill(52, 52, 88, 56, canvas.inkShade(216, 4));
    var shown = try expect.compareCanvases(before, after, .one);
    defer shown.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), shown.regions.len);
    try std.testing.expectEqual(Kind.inserted, shown.regions[0].kind());
    var hidden = try expect.compareCanvases(after, before, .one);
    defer hidden.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), hidden.regions.len);
    try std.testing.expectEqual(Kind.removed, hidden.regions[0].kind());
}

test "a colored edit next to a floating panel remains visible on both sides" {
    var before = try canvas.Canvas.init(256, 144);
    defer before.deinit();
    var after = try canvas.Canvas.init(256, 144);
    defer after.deinit();
    before.line(54, 160, 62, 1, 64);
    paintToast(after, 220);
    after.fill(22, 50, 18, 4, .{ 168, 31, 48, 255 });
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(hasSeparateMark(result.regions, 26, 52, toast_body_x, toast_body_y));
}

test "a two-pixel mark next to a floating panel on a tiny capture remains visible" {
    // A capture this small reports single-pixel regions.
    var before = try canvas.Canvas.init(80, 12);
    defer before.deinit();
    var after = try canvas.Canvas.init(80, 12);
    defer after.deinit();
    after.fill(4, 1, 72, 10, canvas.inkShade(220, 4));
    after.fill(8, 3, 64, 7, canvas.inkShade(36, 4));
    after.fill(5, 1, 2, 1, .{ 168, 31, 48, 255 });
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(hasSeparateMark(result.regions, 5, 1, 40, 6));
}

test "a gray label turning black beside a toast remains two-sided" {
    var before = try canvas.Canvas.init(256, 144);
    defer before.deinit();
    var after = try canvas.Canvas.init(256, 144);
    defer after.deinit();
    before.fill(28, 88, 18, 5, .{ 136, 136, 136, 255 });
    paintToast(after, 220);
    after.fill(28, 88, 18, 5, .{ 0, 0, 0, 255 });
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(hasSeparateMark(result.regions, 34, 90, toast_body_x, toast_body_y));
}

test "a darkened gray label cannot set its own shadow transmission" {
    var before = try canvas.Canvas.init(256, 144);
    defer before.deinit();
    var after = try canvas.Canvas.init(256, 144);
    defer after.deinit();
    before.fill(28, 88, 18, 5, .{ 136, 136, 136, 255 });
    paintToast(after, 230);
    after.fill(28, 88, 18, 5, .{ 115, 115, 115, 255 });
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(hasSeparateMark(result.regions, 34, 90, toast_body_x, toast_body_y));
}

test "narrow, edge-touching and gradient panels retain the old side" {
    var before = try canvas.Canvas.init(300, 164);
    defer before.deinit();
    var after = try canvas.Canvas.init(300, 164);
    defer after.deinit();
    const background: uidiff.Pixel = .{ 240, 240, 240, 255 };
    for ([_]enum { narrow, edge, gradient }{ .narrow, .edge, .gradient }) |profile| {
        @memset(before.pixels, background);
        @memset(after.pixels, background);
        after.fill(18, 48, 264, 72, .{ 225, 225, 225, 255 });
        after.fill(30, 54, 240, 56, .{ 52, 32, 62, 255 });
        switch (profile) {
            .narrow => before.fill(70, 57, 100, 45, .{ 70, 110, 90, 255 }),
            .edge => before.fill(18, 57, 260, 45, canvas.white),
            .gradient => for (0..176) |x| {
                before.fill(60 + x, 57, 1, 45, .{ @intCast(40 + x), 110, 90, 255 });
            },
        }
        before.fill(42, 111, 18, 5, .{ 136, 136, 136, 255 });
        after.fill(42, 111, 18, 5, .{ 115, 115, 115, 255 });
        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        const prior_x: usize = if (profile == .edge) 20 else 90;
        try std.testing.expect(expect.hasRegion(result.regions, .before, prior_x, 80, null));
        try std.testing.expect(expect.hasRegion(result.regions, .after, 120, 80, null));
        try std.testing.expect(hasSeparateMark(result.regions, 48, 113, 120, 80));
    }
}

test "growing or replacing a toast retains the old panel" {
    var before = try canvas.Canvas.init(300, 180);
    defer before.deinit();
    var after = try canvas.Canvas.init(300, 180);
    defer after.deinit();
    before.fill(42, 59, 216, 48, .{ 40, 82, 46, 255 });
    before.line(60, 180, 76, 1, 218);
    // Preserve the backdrop at the old panel's extent until it is covered.
    after.fill(18, 48, 264, 86, .{ 230, 230, 230, 255 });
    after.fill(30, 54, 240, 72, .{ 122, 36, 45, 255 });
    after.line(60, 190, 76, 2, 218);
    before.fill(42, 128, 18, 4, .{ 136, 136, 136, 255 });
    after.fill(42, 128, 18, 4, .{ 115, 115, 115, 255 });
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(expect.hasRegion(result.regions, .before, 48, 88, null));
    try std.testing.expect(expect.hasRegion(result.regions, .after, 48, 88, null));
    try std.testing.expect(hasSeparateMark(result.regions, 48, 129, 120, 88));
}

test "a modal does not hide a changed page behind its scrim" {
    var before, var after = try dimmedPage();
    defer before.deinit();
    defer after.deinit();
    after.fill(52, 52, 88, 56, canvas.inkShade(216, 4));
    after.fill(12, 20, 24, 16, canvas.inkShade(58, 4));
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), result.regions.len);
    try std.testing.expectEqual(Kind.changed, result.regions[0].kind());
    try std.testing.expect(result.regions[0].before != null);
}
