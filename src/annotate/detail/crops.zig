//! Crop context, scaling, and pane painting.
const std = @import("std");
const drawing = @import("../drawing.zig");
const copy = drawing.copy;
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const text = drawing.text;
const canvas = drawing.canvas;
const palette = drawing.palette;
const SheetRect = value.SheetRect;
const PixelRect = value.PixelRect;
const PaneLayout = geometry.PaneLayout;
const Line = canvas.Line;
const Face = text.Face;
const textWidth = text.textWidth;
const outline_gray = palette.outline_gray;
const muted = palette.muted;
const Mark = palette.Mark;
const Pixel = value.Pixel;
const Image = value.Image;
const Crop = geometry.Crop;

/// A common source-to-sheet scale, before rounding pane edges to whole pixels.
pub const Zoom = struct {
    numerator: usize,
    denominator: usize = 1,

    pub fn fit(self: Zoom, source: PixelRect, slot: value.Size) Zoom {
        return self.limitedBy(slot.width, source.width).limitedBy(slot.height, source.height);
    }

    pub fn apply(self: Zoom, source: PixelRect, x: usize, y: usize) Crop {
        return .{
            .source = source,
            .target = .{
                .x = x,
                .y = y,
                .width = @max(1, source.width * self.numerator / self.denominator),
                .height = @max(1, source.height * self.numerator / self.denominator),
            },
        };
    }

    fn limitedBy(self: Zoom, numerator: usize, denominator: usize) Zoom {
        if (numerator * self.denominator >= self.numerator * denominator) return self;
        return .{ .numerator = numerator, .denominator = denominator };
    }
};

const Axis = enum { row, column };
const Direction = enum { lower, higher };

/// Which of up to `capacity` adjacent columns are uniform down a cut, found
/// by reading the cut's rows once instead of striding down each column.
const ColumnBatch = struct {
    first: usize,
    count: usize,
    /// For i < count, bit i is set when column first + i is uniform.
    flags: Flags,

    const Flags = u64;
    /// One flag word's worth of columns; the compiler splits each compare
    /// into vectors of the target's pixel lanes.
    const capacity = @bitSizeOf(Flags);
    const empty: ColumnBatch = .{ .first = 0, .count = 0, .flags = 0 };

    /// Reads the batch that holds column `at`, placed so the search walking
    /// toward `walk` finds the following columns in it, within the image.
    fn read(image: Image, cut: PixelRect, at: usize, walk: Direction) ColumnBatch {
        const count = @min(capacity, image.width);
        const toward = switch (walk) {
            .lower => at -| (capacity - 1),
            .higher => at,
        };
        const first = @min(toward, image.width - count);
        const trim = @divFloor(cut.height, edge_trim_divisor);
        const top = cut.y + trim;
        const reference = image.row(top)[first..][0..count];
        var differs: Flags = 0;
        // Only an image narrower than a batch takes the scalar path.
        if (count == capacity) {
            const Lanes = @Vector(capacity, u32);
            const expected: Lanes = @bitCast(reference[0..capacity].*);
            for (top + 1..cut.bottom() - trim) |y| {
                const pixels: Lanes = @bitCast(image.row(y)[first..][0..capacity].*);
                differs |= value.laneBits(capacity, pixels != expected);
            }
        } else for (top + 1..cut.bottom() - trim) |y| {
            for (image.row(y)[first..][0..count], reference, 0..) |pixel, expected, index| {
                differs |= @as(Flags, @intFromBool(!value.samePixel(pixel, expected))) << @intCast(index);
            }
        }
        return .{ .first = first, .count = count, .flags = ~differs };
    }

    /// Answers whether column `at` of `cut` holds one colour, apart from the
    /// trimmed ends, reading a new batch when `at` lies outside this one.
    fn uniform(self: *ColumnBatch, image: Image, cut: PixelRect, at: usize, walk: Direction) bool {
        if (at < self.first or at - self.first >= self.count) self.* = read(image, cut, at, walk);
        return (self.flags >> @intCast(at - self.first)) & 1 != 0;
    }
};

/// Maximum detail column width at the base UI scale.
pub const max_crop_width = 360;

const max_crop_h = 220;
const detail_inset_px = 3;
const detail_border_px = 3;
const detail_radius_px = 8;
const absent_radius_px = 12;
const absent_border_px = 2;
/// Sheet pixels of the absent-side slot kept free around its label.
const absent_label_room = 8;
const detail_zoom_target_px = 120;
const base_context_px = 20;
const edge_trim_divisor = 32;
/// Maximum source-pixel extension to recover a cut line.
const context_search_px = 48;
const wide_crop_context_px = 24;
// Require a band of empty paint: a single blank column can be between letters.
const text_row_gap_px = 3;
const text_column_gap_px = 24;
// Words and list summaries can extend farther sideways than a line is tall.
const text_column_search_px = max_crop_width;

/// Plans both detail crops at the largest common zoom that fits their slots.
pub fn cropPair(pair: value.Pair, boxes: std.EnumArray(value.Side, ?PixelRect), x: std.EnumArray(value.Side, usize), y: usize, slot: usize, pane_layout: PaneLayout) std.EnumArray(value.Side, ?Crop) {
    const inset = pane_layout.px(detail_inset_px);
    const available: value.Size = .{ .width = slot - 2 * inset, .height = pane_layout.px(max_crop_h) - 2 * inset };
    const target = pane_layout.px(detail_zoom_target_px);
    var zoom: Zoom = .{ .numerator = target };
    var windows: std.EnumArray(value.Side, ?PixelRect) = .initFill(null);
    for (std.enums.values(value.Side), boxes.values, &windows.values) |side, box, *window| {
        const image = pair.get(side);
        const region = box orelse continue;
        const long = @max(region.width, region.height);
        const from = cropBounds(image, region, pane_layout);
        window.* = from;
        zoom = zoom.limitedBy((target + long - 1) / long, 1).fit(from, available);
    }
    // Keep integer enlargement so text and edges stay crisp.
    if (zoom.numerator >= zoom.denominator) zoom = .{ .numerator = zoom.numerator / zoom.denominator };
    var crops: std.EnumArray(value.Side, ?Crop) = .initFill(null);
    for (&crops.values, windows.values, x.values) |*crop, from, left| {
        if (from) |window| crop.* = zoom.apply(window, left + inset, y + inset);
    }
    return crops;
}

/// Returns a close-up crop's sheet height with its border above and below.
pub fn framedHeight(crop: Crop, pane_layout: PaneLayout) usize {
    return crop.target.height + 2 * pane_layout.px(detail_border_px);
}

/// Draws the detail crop or its absent-side label on one row.
pub noinline fn drawDetail(line: Line, crop: ?Crop, image: Image, x: usize, slot: usize, top: usize, height: usize, mark: Mark, pane_layout: PaneLayout) void {
    if (crop) |p| {
        const border = pane_layout.px(detail_border_px);
        const rect = p.target.outset(border);
        if (!rect.containsRow(line.y)) return;
        paintCrop(line, p, image);
        line.stroke(rect, pane_layout.px(detail_radius_px), border, mark.tint());
    } else {
        const rect: SheetRect = .{ .x = x, .y = top, .width = slot, .height = height };
        line.stroke(rect, pane_layout.px(absent_radius_px), pane_layout.px(absent_border_px), outline_gray);
        const label = copy.not_on_side;
        const size = @max(1, @min(pane_layout.px(text.caption_size), text.caption_size * (rect.width -| absent_label_room) / textWidth(.regular, text.caption_size, label)));
        line.text(x + (rect.width -| textWidth(.regular, size, label)) / 2, top + (height - Face.regular.height(size)) / 2, label, .regular, size, muted);
    }
}

/// Paints one row of a mapped crop without allocating pixels.
pub fn paintCrop(line: Line, crop: Crop, image: Image) void {
    if (!crop.target.containsRow(line.y)) return;
    const output = line.pixels[crop.target.x..][0..crop.target.width];
    cropRow(crop, image, line.y - crop.target.y, output);
}

fn cropRow(c: Crop, image: Image, y: usize, output: []Pixel) void {
    const first_y = c.source.y + y * c.source.height / c.target.height;
    if (c.source.width <= c.target.width and c.source.height <= c.target.height) {
        const source = image.rowSegment(first_y, c.source.x, c.source.width);
        if (source.len == output.len) {
            @memcpy(output, source);
        } else {
            for (output, 0..) |*pixel, x| pixel.* = source[x * source.len / output.len];
        }
        return;
    }
    const end_y = @max(first_y + 1, c.source.y + (y + 1) * c.source.height / c.target.height);
    var first_x = c.source.x;
    for (output, 0..) |*pixel, x| {
        const edge_x = c.source.x + (x + 1) * c.source.width / c.target.width;
        const end_x = @max(first_x + 1, edge_x);
        var totals: @Vector(4, u32) = @splat(0);
        for (first_y..end_y) |source_y| {
            for (image.row(source_y)[first_x..end_x]) |p| totals += @as(@Vector(4, u8), p);
        }
        const count: u32 = @intCast((end_x - first_x) * (end_y - first_y));
        pixel.* = @as(@Vector(4, u8), @intCast((totals + @as(@Vector(4, u32), @splat(count / 2))) / @as(@Vector(4, u32), @splat(count))));
        first_x = edge_x;
    }
}

// Snap to a nearby band of empty paint, extending first and trimming only
// when the band can be reached without crossing the edited rectangle.
fn growContext(image: Image, initial: PixelRect, edit: PixelRect, reach: usize, column_reach: usize) PixelRect {
    var grown = initial;
    setCropRows(image, &grown, initial, edit, reach);
    const left = backgroundEdge(.column, .lower, image, grown, initial.x, edit.x, column_reach);
    const right = backgroundEdge(.column, .higher, image, grown, initial.right() - 1, edit.right() - 1, column_reach) + 1;
    grown.x = left;
    grown.width = right - left;
    // A newly included column can contain ink on a previously clear edge.
    if (grown.x != initial.x or grown.width != initial.width) setCropRows(image, &grown, initial, edit, reach);
    return grown;
}

fn setCropRows(image: Image, crop_: *PixelRect, initial: PixelRect, edit: PixelRect, reach: usize) void {
    const top = backgroundEdge(.row, .lower, image, crop_.*, initial.y, edit.y, reach);
    const bottom = backgroundEdge(.row, .higher, image, crop_.*, initial.bottom() - 1, edit.bottom() - 1, reach) + 1;
    crop_.y = top;
    crop_.height = bottom - top;
}

// Share the search between all four edges of the crop.
noinline fn backgroundEdge(axis: Axis, direction: Direction, image: Image, cut: PixelRect, edge: usize, edit_edge: usize, reach: usize) usize {
    const extent = if (axis == .row) image.height else image.width;
    const gap: usize = if (axis == .row) text_row_gap_px else text_column_gap_px;
    const lower = direction == .lower;
    const available = if (lower) edge else extent - 1 - edge;
    for ([_]bool{ false, true }) |trim| {
        const limit = if (trim) (if (lower) edit_edge - edge else edge - edit_edge) else @min(reach, available);
        const backwards = lower != trim;
        var columns: ColumnBatch = .empty;
        var clear: usize = 0;
        for (0..limit + 1) |step| {
            const at = if (backwards) edge - step else edge + step;
            const uniform = switch (axis) {
                .row => uniformRow(image, cut, at),
                .column => columns.uniform(image, cut, at, if (backwards) .lower else .higher),
            };
            clear = if (uniform) clear + 1 else 0;
            if (clear == gap) return if (backwards) at + gap - 1 else at - (gap - 1);
        }
        if (!trim and limit == available) return if (lower) 0 else extent - 1;
    }
    return edge;
}

fn uniformRow(image: Image, cut: PixelRect, at: usize) bool {
    const trim = @divFloor(cut.width, edge_trim_divisor);
    const pixels = image.row(at)[cut.x + trim .. cut.right() - trim];
    for (pixels[1..]) |pixel| {
        if (!value.samePixel(pixels[0], pixel)) return false;
    }
    return true;
}

fn cropBounds(image: Image, box: PixelRect, pane_layout: PaneLayout) PixelRect {
    var from = box.outset(pane_layout.px(base_context_px));
    from.width = @min(from.width, image.width - from.x);
    from.height = @min(from.height, image.height - from.y);
    // An edit already wider than its slot needs less surrounding paint. Skip a
    // nearby partial line before it makes the whole crop smaller to read.
    const search: usize = if (box.width >= pane_layout.px(max_crop_width)) wide_crop_context_px else context_search_px;
    return growContext(image, from, box, pane_layout.px(search), pane_layout.px(text_column_search_px));
}

fn singleCrop(image: Image, box: PixelRect, slot: usize, pane_layout: PaneLayout) Crop {
    return cropPair(.{ .before = image, .after = image }, .init(.{ .before = box, .after = null }), .initFill(0), 0, slot, pane_layout).get(.before).?;
}

test "paired close-ups render enlarged content at the same zoom" {
    const width = 180;
    const height = 130;
    var before_pixels: [width * height]Pixel = @splat(palette.white);
    var after_pixels = before_pixels;
    const old: PixelRect = .{ .x = 40, .y = 40, .width = 30, .height = 12 };
    const new: PixelRect = .{ .x = 40, .y = 40, .width = 60, .height = 18 };
    for (old.y..old.bottom()) |y| @memset(before_pixels[y * width + old.x ..][0..old.width], palette.ink);
    for (new.y..new.bottom()) |y| @memset(after_pixels[y * width + new.x ..][0..new.width], palette.ink);
    const before: Image = .{ .width = width, .height = height, .pixels = &before_pixels };
    const after: Image = .{ .width = width, .height = height, .pixels = &after_pixels };
    const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = 100, .numerator = 1, .denominator = 1 };
    const pair = cropPair(.{ .before = before, .after = after }, .init(.{ .before = old, .after = new }), .initFill(0), 0, max_crop_width, pane_layout);
    const a = pair.get(.before).?;
    const b = pair.get(.after).?;
    try std.testing.expectEqual(a.target.width * b.source.width, b.target.width * a.source.width);
    try std.testing.expectEqual(a.target.height * b.source.height, b.target.height * a.source.height);
    var counts: [2]usize = @splat(0);
    var output: [max_crop_width]Pixel = undefined;
    for ([_]Crop{ a, b }, [_]Image{ before, after }, [_]PixelRect{ old, new }, &counts) |crop, image, box, *count| {
        const y = (box.y - crop.source.y) * crop.target.height / crop.source.height;
        cropRow(crop, image, y, output[0..crop.target.width]);
        for (output[0..crop.target.width]) |pixel| count.* += @intFromBool(value.samePixel(pixel, palette.ink));
    }
    try std.testing.expectEqual(new.width * counts[0], old.width * counts[1]);
    try std.testing.expect(counts[1] > counts[0]);
}

test "close-ups enlarge a tiny edit and average samples when shrinking" {
    const ink = palette.ink;
    const white = palette.white;
    const pixels = [_]Pixel{ ink, white, ink, white };
    const image: Image = .{ .width = 4, .height = 1, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 1, .y = 0, .width = 1, .height = 1 }, pane_layout.px(max_crop_width), pane_layout);
    try std.testing.expect(crop.target.width / crop.source.width >= 80);
    try std.testing.expectEqual(crop.target.width / crop.source.width, crop.target.height / crop.source.height);

    const down: Crop = .{ .source = .{ .x = 0, .y = 0, .width = 4, .height = 1 }, .target = .{ .x = 0, .y = 0, .width = 2, .height = 1 } };
    var output: [2]Pixel = undefined;
    cropRow(down, image, 0, &output);
    try std.testing.expectEqualSlices(Pixel, &.{ .{ 140, 140, 141, 255 }, .{ 140, 140, 141, 255 } }, &output);
}

test "close-up bounds extend outward to nearby blank rows" {
    const ink = palette.ink;
    const white = palette.white;
    var pixels: [52 * 96]Pixel = @splat(white);
    for (10..21) |y| pixels[y * 52 + 20] = ink;
    for (64..73) |y| pixels[y * 52 + 20] = ink;
    const image: Image = .{ .width = 52, .height = 96, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const cut = cropBounds(image, .{ .x = 18, .y = 38, .width = 12, .height = 8 }, pane_layout);
    try std.testing.expectEqual(@as(usize, 9), cut.y);
    try std.testing.expectEqual(@as(usize, 74), cut.y + cut.height);
}
test "a narrow close-up keeps the complete labels above and beside an edit" {
    const width = 140;
    const height = 110;
    var pixels: [width * height]Pixel = @splat(palette.white);
    // The nominal crop starts inside the first line and cuts the label on the right.
    for (23..35) |y| @memset(pixels[y * width + 53 ..][0..24], palette.ink);
    for (48..56) |y| @memset(pixels[y * width + 68 ..][0..27], palette.ink);
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 62, .y = 50, .width = 6, .height = 5 }, pane_layout.px(90), pane_layout);
    try std.testing.expect(crop.source.y < 23);
    try std.testing.expect(crop.source.right() > 95);
}

test "detail crop clips the height of a one-pixel-wide source" {
    const height = max_crop_h * 2;
    const pixels: [height]Pixel = @splat(palette.white);
    const image: Image = .{ .width = 1, .height = height, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 0, .y = 0, .width = 1, .height = height }, pane_layout.px(max_crop_width), pane_layout);
    try std.testing.expectEqual(@as(usize, 1), crop.target.width);
    try std.testing.expectEqual(pane_layout.px(max_crop_h) - 2 * pane_layout.px(detail_inset_px), crop.target.height);
}

test "close-up edges do not stop in a gap between characters" {
    const width = 160;
    const height = 110;
    var pixels: [width * height]Pixel = @splat(palette.white);
    for (20..33) |y| {
        for ([_]usize{ 36, 43, 50, 57, 64, 71 }) |x| @memset(pixels[y * width + x ..][0..5], palette.ink);
    }
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const initial: PixelRect = .{ .x = 55, .y = 27, .width = 50, .height = 50 };
    const edit: PixelRect = .{ .x = 75, .y = 48, .width = 12, .height = 8 };
    const result = growContext(image, initial, edit, context_search_px, text_column_search_px);
    try std.testing.expect(result.x < 36);
    try std.testing.expect(result.y < 20);
}

test "close-up trims an unattainable text edge while retaining the edit" {
    const width = 120;
    const height = 180;
    var pixels: [width * height]Pixel = @splat(palette.white);
    // The leading edge starts in ink whose start is beyond the outward reach.
    for (0..64) |y| pixels[y * width + width / 2] = palette.ink;
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const initial: PixelRect = .{ .x = 20, .y = 27, .width = 60, .height = 95 };
    const edit: PixelRect = .{ .x = 40, .y = 80, .width = 20, .height = 8 };
    const result = growContext(image, initial, edit, 12, 12);
    try std.testing.expectEqual(@as(usize, 64), result.y);
    try std.testing.expect(result.y <= edit.y);
    try std.testing.expect(result.bottom() >= edit.bottom());
}

test "a wide close-up keeps a neighbouring partial line out of its context" {
    const width = 560;
    const height = 220;
    var pixels: [width * height]Pixel = @splat(palette.white);
    for (113..153) |y| pixels[y * width + 180] = palette.ink;
    const image: Image = .{ .width = width, .height = height, .pixels = &pixels };
    const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = 100, .numerator = 1, .denominator = 1 };
    const edit: PixelRect = .{ .x = 30, .y = 50, .width = 380, .height = 50 };
    const crop = singleCrop(image, edit, max_crop_width, pane_layout);
    try std.testing.expect(crop.source.bottom() >= edit.bottom());
    try std.testing.expect(crop.source.bottom() <= 113);
    try std.testing.expect(crop.target.width <= max_crop_width);
}

test "a column batch agrees with a column-by-column check in both directions" {
    const width = 150;
    const height = 70;
    var pixels: [width * height]Pixel = @splat(palette.white);
    var prng: std.Random.DefaultPrng = .init(0xc01);
    const random = prng.random();
    for (0..width) |x| {
        if (random.boolean()) pixels[random.intRangeLessThan(usize, 0, height) * width + x] = palette.ink;
    }
    const cut: PixelRect = .{ .x = 0, .y = 5, .width = width, .height = 60 };
    const trim = @divFloor(cut.height, edge_trim_divisor);
    // The narrow image is read pixel by pixel, the wide one as vectors.
    for ([_]usize{ ColumnBatch.capacity - 9, width }) |image_width| {
        const image: Image = .{ .width = image_width, .height = height, .pixels = pixels[0 .. image_width * height] };
        for ([_]Direction{ .lower, .higher }) |walk| {
            var batch: ColumnBatch = .empty;
            for (0..image_width) |step| {
                const at = if (walk == .lower) image_width - 1 - step else step;
                var expected = true;
                for (cut.y + trim + 1..cut.bottom() - trim) |y| {
                    if (!value.samePixel(image.row(y)[at], image.row(cut.y + trim)[at])) expected = false;
                }
                try std.testing.expectEqual(expected, batch.uniform(image, cut, at, walk));
            }
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
