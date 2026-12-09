//! End-to-end alignment of independent column lanes and strides.

const std = @import("std");
const uidiff = @import("uidiff");
const uidiff_testing = @import("uidiff_testing");
const expect = uidiff_testing.expect;
const canvas = uidiff_testing.canvas;
const Box = uidiff.Box;
const Pixel = uidiff.Pixel;
const region_min_pixels = uidiff.region_min_pixels;
const Kind = uidiff.Kind;
const region_padding = uidiff.region_padding;

/// The panel painted into the main column's inserted rows.
const banner: uidiff.PixelRect = .{ .x = 100, .y = 44, .width = 200, .height = 50 };

/// The fixed sidebar's columns, from x 0.
const sidebar_width = 60;

/// The main column's first x.
const main_x = 96;

/// The row above which the main column stays and below which it moves down.
const split_row = 40;

/// The rows the main column grows by at `split_row`.
const inserted_rows = 60;

fn sidebarPage() !canvas.Canvas {
    var before = try canvas.Canvas.init(320, 400);
    before.text(4, 56, 6, 100, 30);
    before.text(96, 316, 6, 0, 30);
    return before;
}

fn growMainColumn(before: canvas.Canvas) !canvas.Canvas {
    const height = before.view.height;
    var after = try canvas.Canvas.init(before.view.width, height + inserted_rows);
    after.copyColumns(0, before, 0, height, 0, sidebar_width);
    shiftMainColumn(after, before, banner.width);
    return after;
}

/// Copies before's main column into after, moved down by `inserted_rows`
/// below `split_row`, and paints the banner, `banner_width` wide, in the gap.
fn shiftMainColumn(after: canvas.Canvas, before: canvas.Canvas, banner_width: usize) void {
    const width = before.view.width;
    after.copyColumns(0, before, 0, split_row, main_x, width);
    after.copyColumns(split_row + inserted_rows, before, split_row, before.view.height, main_x, width);
    after.fill(banner.x, banner.y, banner_width, banner.height, .{ 200, 220, 240, 255 });
}

fn fillCardList(image: canvas.Canvas, inserted: ?usize) void {
    for (0..13) |index| {
        const content = if (inserted) |at| if (index == at) 90 else index - @intFromBool(index > at) else index;
        canvas.paintCard(image, 190, 14 + 40 * index, 401, 33, content);
    }
}

fn strokeRounded(image: canvas.Canvas, top: usize, radius: usize) void {
    const left = 220;
    const width = 540;
    const height = 200;
    const stroke = 2;
    for (0..height) |y| for (0..width) |x| {
        if (!insideRounded(x, y, width, height, radius)) continue;
        if (x >= stroke and x < width - stroke and y >= stroke and y < height - stroke and
            insideRounded(x - stroke, y - stroke, width - 2 * stroke, height - 2 * stroke, radius - stroke)) continue;
        image.row(top + y)[left + x] = .{ 100, 100, 105, 255 };
    };
}

fn insideRounded(x: usize, y: usize, width: usize, height: usize, radius: usize) bool {
    const dx = radius -| @min(x, width - 1 - x);
    const dy = radius -| @min(y, height - 1 - y);
    return dx * dx + dy * dy <= radius * radius;
}

test "card corner edits never align their narrow border columns as moves" {
    var before = try canvas.Canvas.init(800, 600);
    defer before.deinit();
    var after = try canvas.Canvas.init(800, 600);
    defer after.deinit();
    @memset(before.pixels, .{ 245, 245, 247, 255 });
    @memset(after.pixels, .{ 245, 245, 247, 255 });
    for ([_]usize{ 60, 300 }) |y| {
        strokeRounded(before, y, 4);
        strokeRounded(after, y, 16);
        // A separator can have the same ink as the outline.
        if (y == 300) {
            const edge = before.row(y)[480];
            before.fill(222, y + 99, 536, 2, edge);
            after.fill(222, y + 99, 536, 2, edge);
        }
    }
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.moves.len);
    try std.testing.expectEqual(@as(usize, 2), result.regions.len);
    for (result.regions) |edit| {
        try std.testing.expectEqual(Kind.changed, edit.kind());
        try std.testing.expectEqual(edit.before, edit.after);
    }
}

test "a blank sidebar group keeps a new mark stationary beside inserted cards" {
    var before = try canvas.Canvas.init(600, 500);
    defer before.deinit();
    var after = try canvas.Canvas.init(600, 500);
    defer after.deinit();
    const sidebar: Pixel = .{ 235, 238, 245, 255 };
    before.fill(0, 0, 180, 500, sidebar);
    for (0..10) |index| before.line(12, 55, 20 + 36 * index, 19 + index, 40);
    fillCardList(before, null);
    for ([_]struct { x: usize, y: usize }{
        .{ .x = 60, .y = 92 },
        .{ .x = 130, .y = 122 },
        .{ .x = 160, .y = 142 },
        .{ .x = 130, .y = 205 },
        .{ .x = 160, .y = 390 },
    }) |mark| {
        @memcpy(after.pixels, before.pixels);
        after.fill(180, 0, 420, 500, canvas.white);
        fillCardList(after, 3);
        after.fill(mark.x, mark.y, 17, 17, .{ 200, 40, 40, 255 });

        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), result.regions.len);
        try std.testing.expect(expect.hasRegion(result.regions, .before, mark.x + 4, mark.y + 6, .changed));
        try std.testing.expect(expect.hasRegion(result.regions, .after, mark.x + 4, mark.y + 6, .changed));
        try std.testing.expect(expect.hasRegion(result.regions, .after, 560, 150, .inserted));
        try std.testing.expectEqual(@as(usize, 1), result.moves.len);
        try std.testing.expectEqual(@as(isize, 40), result.moves[0].displacement());
        try std.testing.expect(result.moves[0].columns.x >= 180);
        try std.testing.expect(result.moves[0].columns.width >= 380);
    }
}

test "added columns and changed overlap survive different strides" {
    var before = try canvas.Canvas.init(40, 40);
    defer before.deinit();
    var after = try canvas.Canvas.init(50, 40);
    defer after.deinit();
    after.block(10, 10);
    const mark = expect.paddedBox(10, 10, canvas.block_size, canvas.block_size);
    try expect.check(before, after, .one, &.{ .{ .after = Box.fromPixels(40 - region_padding, 0, 10 + region_padding, 40) }, .{ .before = mark, .after = mark } });
}

test "stationary sidebar with a small color difference does not prevent a 606-pixel column shift" {
    const height = 1400;
    const at = 80;
    const shift = 606;
    var before = try canvas.Canvas.init(100, height);
    defer before.deinit();
    var after = try canvas.Canvas.init(100, height);
    defer after.deinit();
    for (0..height) |y| before.red(2, y, 10, 1, @intCast((y * 7) % 250));
    canvas.paintBands(before, 30, 70);
    @memcpy(after.pixels, before.pixels);
    for (0..height) |y| after.row(y)[2][1] = 254;
    for (at..height) |y| {
        if (y < at + shift) {
            @memset(after.row(y)[20..], canvas.white);
        } else @memcpy(after.row(y)[20..], before.row(y - shift)[20..]);
    }
    after.red(35, 90, 40, 40, 90);
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), result.regions.len);
    try std.testing.expectEqual(Kind.inserted, result.regions[0].kind());
    const box = result.regions[0].after.?;
    try std.testing.expect(box.x >= 20 and box.y >= at - region_padding and box.bottom() <= at + shift + region_padding);
}

test "wider viewport aligns rows and shows only the added strip" {
    var before = try canvas.Canvas.init(70, 90);
    defer before.deinit();
    var after = try canvas.Canvas.init(80, 90);
    defer after.deinit();
    before.red(8, 0, 15, 4, 0);
    before.red(18, 30, 22, 6, 0);
    before.red(14, 62, 10, 5, 0);
    for (0..88) |y| @memcpy(after.row(y + 2)[0..70], before.row(y));
    try expect.checkInsertion(before, after, Box.fromPixels(70 - region_padding, 0, 10 + region_padding, 90));
}

test "a growing main column aligns beside a static sidebar" {
    var before = try sidebarPage();
    defer before.deinit();
    var after = try growMainColumn(before);
    defer after.deinit();
    try expect.check(before, after, .one, &.{.{ .after = Box.fromRect(banner.outset(region_padding)) }});
}

test "growing and shrinking columns keep their insertion and independent edits" {
    var before = try sidebarPage();
    defer before.deinit();
    const cases = [_]struct { x: usize, y: usize, width: usize, height: usize, kind: Kind, tone: u8 = 30 }{
        .{ .x = 200, .y = 300, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 20, .y = 300, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 20, .y = 430, .width = 20, .height = 8, .kind = .inserted },
        .{ .x = 0, .y = 400, .width = 60, .height = 60, .kind = .inserted, .tone = 230 },
        .{ .x = 30, .y = 399, .width = 2, .height = 61, .kind = .changed, .tone = 120 },
        .{ .x = 150, .y = 20, .width = 3, .height = 6, .kind = .inserted },
        .{ .x = 150, .y = 150, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 150, .y = 250, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 150, .y = 300, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 150, .y = 380, .width = 3, .height = 6, .kind = .changed },
        .{ .x = 150, .y = 440, .width = 3, .height = 6, .kind = .changed },
    };
    for (cases) |edit| {
        var after = try growMainColumn(before);
        defer after.deinit();
        after.fill(edit.x, edit.y, edit.width, edit.height, canvas.inkShade(edit.tone, 4));
        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(expect.hasRegion(result.regions, .after, 120, 50, .inserted));
        try std.testing.expect(expect.hasRegion(result.regions, .after, edit.x + @divFloor(edit.width, 2), edit.y + @divFloor(edit.height, 2), edit.kind));
        if (edit.y != 20) try std.testing.expectEqual(@as(usize, 2), result.regions.len);
        if (edit.x == 200) {
            var reverse = try expect.compareCanvases(after, before, .one);
            defer reverse.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 2), reverse.regions.len);
            try std.testing.expect(expect.hasRegion(reverse.regions, .before, 120, 50, .removed));
            try std.testing.expect(expect.hasRegion(reverse.regions, .before, 201, 302, .changed));
        }
    }
}

test "both moving columns preserve a two-sided edit in each" {
    const height = 400;
    var before = try sidebarPage();
    defer before.deinit();
    const width = before.view.width;
    var after = try canvas.Canvas.init(width, height);
    defer after.deinit();
    // The sidebar moves too: 20 rows open at its row 30, its own split.
    after.copyColumns(0, before, 0, 30, 0, sidebar_width);
    after.copyColumns(50, before, 30, height - 20, 0, sidebar_width);
    after.copyColumns(0, before, 0, split_row, main_x, width);
    after.copyColumns(split_row + inserted_rows, before, split_row, height - inserted_rows, main_x, width);
    after.fill(4, 32, 50, 16, .{ 220, 200, 240, 255 });
    after.fill(banner.x, banner.y, banner.width, banner.height, .{ 200, 220, 240, 255 });
    after.fill(28, 302, 3, 6, canvas.inkShade(30, 4));
    after.fill(200, 250, 3, 6, canvas.inkShade(30, 4));
    var result = try expect.compareCanvases(before, after, .one);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), result.regions.len);
    try std.testing.expect(expect.hasRegion(result.regions, .after, 29, 304, .changed));
    try std.testing.expect(expect.hasRegion(result.regions, .after, 201, 252, .changed));
}

test "sparse marks and real extensions survive independent column alignment" {
    var before = try sidebarPage();
    defer before.deinit();
    var after = try growMainColumn(before);
    defer after.deinit();
    for ([_]struct { x: usize, y: usize, width: usize, height: usize }{
        .{ .x = 20, .y = 430, .width = 2, .height = 2 },
        .{ .x = 20, .y = 430, .width = 1, .height = 4 },
        .{ .x = 20, .y = 430, .width = 4, .height = 1 },
        .{ .x = 20, .y = 450, .width = 1, .height = 1 },
        .{ .x = 5, .y = 455, .width = 30, .height = 1 },
        .{ .x = 20, .y = 430, .width = 10, .height = 10 },
    }, 0..) |m, i| {
        const tone: u8 = if (i == 5) 240 else 30;
        after.fill(m.x, m.y, m.width, m.height, canvas.inkShade(tone, 4));
        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(expect.hasRegion(result.regions, .after, 120, 50, .inserted));
        try std.testing.expectEqual(m.width * m.height >= region_min_pixels, expect.hasRegion(result.regions, .after, m.x, m.y, .inserted));
        var reverse = try expect.compareCanvases(after, before, .one);
        defer reverse.deinit(std.testing.allocator);
        try std.testing.expectEqual(m.width * m.height >= region_min_pixels, expect.hasRegion(reverse.regions, .before, m.x, m.y, .removed));
        after.fill(m.x, m.y, m.width, m.height, canvas.white);
    }
}

test "independently aligned columns retain clipped text and different strides" {
    var full = try canvas.Canvas.init(320, 480);
    defer full.deinit();
    full.text(4, 56, 6, 100, 30);
    full.text(96, 296, 6, 0, 30);
    // This scene keeps its own panel, narrower than `banner`.
    const banner_width = 180;
    const Exact = struct { region_count: usize, inserted_x: usize, inserted_y: usize };
    const cases = [_]struct { width: usize, height: usize, sidebar_growth: usize, mark_x: usize, mark_y: usize, mark_width: usize, exact: ?Exact = null }{
        .{ .width = 300, .height = 400, .sidebar_growth = 0, .mark_x = 20, .mark_y = 440, .mark_width = 6 },
        .{ .width = 320, .height = 403, .sidebar_growth = inserted_rows, .mark_x = 30, .mark_y = 300, .mark_width = 3, .exact = .{ .region_count = 3, .inserted_x = 30, .inserted_y = 440 } },
    };
    for (cases) |page| {
        const width = page.width;
        const height = page.height;
        var before = try canvas.Canvas.init(width, height);
        defer before.deinit();
        before.copyColumns(0, full, 0, height, 0, width);
        var after = try canvas.Canvas.init(320, height + inserted_rows);
        defer after.deinit();
        after.copyColumns(0, full, 0, height + page.sidebar_growth, 0, sidebar_width);
        shiftMainColumn(after, before, banner_width);
        const x = page.mark_x;
        const y = page.mark_y;
        after.fill(x, y, page.mark_width, 6, canvas.inkShade(30, 4));
        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(expect.hasRegion(result.regions, .after, 120, 50, .inserted));
        try std.testing.expect(expect.hasRegion(result.regions, .after, x + 2, y + 2, null));
        if (page.exact) |exact| {
            try std.testing.expectEqual(exact.region_count, result.regions.len);
            try std.testing.expect(expect.hasRegion(result.regions, .after, exact.inserted_x, exact.inserted_y, .inserted));
            try std.testing.expect(expect.hasRegion(result.regions, .after, x + 2, y + 2, .changed));
            for (result.regions) |region| {
                if (region.kind() != .changed) continue;
                try std.testing.expect(region.after.?.width <= @as(f64, @floatFromInt(page.mark_width + 2 * region_padding)));
            }
        }
    }
}

test "a moved main column describes its own x span beside a fixed sidebar" {
    var before = try canvas.Canvas.init(320, 400);
    defer before.deinit();
    before.text(4, 56, 50, 100, 30);
    before.text(96, 316, 50, 0, 30);
    before.fill(0, 0, 320, 40, canvas.inkShade(45, 4));
    before.fill(0, 350, 320, 50, canvas.inkShade(60, 4));
    var after = try canvas.Canvas.init(320, 400);
    defer after.deinit();
    @memcpy(after.pixels, before.pixels);
    after.fill(96, 40, 224, 310, canvas.inkShade(255, 4));
    after.copyColumns(40, before, 40, 120, 96, 320);
    after.copyColumns(160, before, 120, 310, 96, 320);
    after.fill(100, 124, 200, 32, .{ 200, 220, 240, 255 });
    for (0..2) |pass| {
        if (pass == 1) after.fill(20, 200, 3, 6, canvas.inkShade(30, 4));
        var result = try expect.compareCanvases(before, after, .one);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(pass + 1, result.regions.len);
        try std.testing.expectEqual(@as(usize, 1), result.moves.len);
        try std.testing.expectEqual(@as(usize, 96), result.moves[0].columns.x);
        try std.testing.expectEqual(@as(usize, 217), result.moves[0].columns.width);
        try std.testing.expectEqual(@as(isize, 40), result.moves[0].displacement());
    }
}

test "a compact insertion at the end of a narrow column retains its shift" {
    var before = try canvas.Canvas.init(400, 600);
    defer before.deinit();
    before.fill(140, 20, 250, 520, canvas.inkShade(235, 4));
    for (0..20) |i| before.fill(20, 10 + 18 * i, 18, if (i == 19) 4 else 7, canvas.inkShade(@intCast(20 + i), 4));
    var after = try canvas.Canvas.init(400, 600);
    defer after.deinit();
    @memcpy(after.pixels, before.pixels);
    const row = 10 + 19 * 18;
    after.copyColumns(row + 20, before, row, 580, 20, 38);
    after.fill(20, row, 18, 20, .{ 200, 220, 240, 255 });
    var found = try expect.compareCanvases(before, after, .one);
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), found.regions.len);
    try std.testing.expectEqual(Kind.inserted, found.regions[0].kind());
    try std.testing.expect(found.moves.len != 0);
    try std.testing.expectEqual(@as(isize, 20), found.moves[0].displacement());
}

test "solid overpaints of repeated lines stay two-sided across column widths" {
    for ([_]usize{ 600, 2000 }) |height| {
        var before = try canvas.Canvas.init(400, height);
        defer before.deinit();
        var after = try canvas.Canvas.init(400, height);
        defer after.deinit();
        var y: usize = 10;
        while (y + 10 < height) : (y += 18) before.line(10, 170, y, @divFloor(y, 18), 30);
        for ([_]struct { first: usize, end: usize }{
            .{ .first = 50, .end = 121 },
            .{ .first = 10, .end = 191 },
            .{ .first = 10, .end = 231 },
            .{ .first = 0, .end = 400 },
        }) |columns| {
            y = 40;
            while (y < height - 80) : (y += 37) {
                for ([_]usize{ 8, 20, 41 }) |fill_height| {
                    @memcpy(after.pixels, before.pixels);
                    after.fill(columns.first, y, columns.end - columns.first, fill_height, .{ 255, 0, 0, 255 });
                    var found = try expect.compareCanvases(before, after, .one);
                    defer found.deinit(std.testing.allocator);
                    try std.testing.expectEqual(@as(usize, 1), found.regions.len);
                    try std.testing.expectEqual(@as(usize, 0), found.moves.len);
                    try std.testing.expectEqual(found.regions[0].before.?, found.regions[0].after.?);
                }
            }
        }
    }
}
