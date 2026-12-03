//! Crop context, scaling, and drawing close-ups on sheet rows.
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
const BaseUnit = geometry.BaseUnit;
const Axis = value.Axis;
const Line = canvas.Line;
const Face = text.Face;
const textWidth = text.textWidth;
const outline_gray = palette.outline_gray;
const muted = palette.muted;
const Mark = palette.Mark;
const Pixel = value.Pixel;
const Image = value.Image;
const Crop = geometry.Crop;
const Zoom = geometry.Zoom;
const CssPx = value.CssPx;
const Scale = value.Scale;

const Direction = enum { lower, higher };

/// How far a close-up's edges search for a band of blank paint along one
/// axis, and how wide that band must be, in a capture's device pixels.
const AxisReach = struct { distance: usize, gap: usize };

/// A close-up's search along rows and along columns.
const Reach = struct {
    row: AxisReach,
    column: AxisReach,

    /// Converts the CSS distances for a capture at scale, searching rows as
    /// far as search.
    fn init(scale: Scale, search: CssPx, image: Image) Reach {
        return .{
            .row = .{ .distance = toWholeDevice(scale, search, image), .gap = toWholeDevice(scale, text_row_gap, image) },
            .column = .{ .distance = toWholeDevice(scale, text_column_search, image), .gap = toWholeDevice(scale, text_column_gap, image) },
        };
    }
};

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
        const top, const end = trimmedAcross(cut, .column);
        const reference = image.row(top)[first..][0..count];
        var differs: Flags = 0;
        // Only an image narrower than a batch takes the scalar path.
        if (count == capacity) {
            const Lanes = @Vector(capacity, u32);
            const expected: Lanes = @bitCast(reference[0..capacity].*);
            for (top + 1..end) |y| {
                const pixels: Lanes = @bitCast(image.row(y)[first..][0..capacity].*);
                differs |= value.laneBits(capacity, pixels != expected);
            }
        } else for (top + 1..end) |y| {
            for (image.row(y)[first..][0..count], reference, 0..) |pixel, expected, index| {
                differs |= @as(Flags, @intFromBool(!value.samePixel(pixel, expected))) << @intCast(index);
            }
        }
        return .{ .first = first, .count = count, .flags = ~differs };
    }

    /// Answers whether column `at` of `cut` holds one color, apart from the
    /// trimmed ends, reading a new batch when `at` lies outside this one.
    fn uniform(self: *ColumnBatch, image: Image, cut: PixelRect, at: usize, walk: Direction) bool {
        if (at < self.first or at - self.first >= self.count) self.* = read(image, cut, at, walk);
        return (self.flags >> @intCast(at - self.first)) & 1 != 0;
    }
};

/// Maximum detail column width.
pub const max_crop_width: BaseUnit = .init(360);

const max_crop_height: BaseUnit = .init(220);
const detail_inset: BaseUnit = .init(3);
const detail_border: BaseUnit = .init(3);
const detail_radius: BaseUnit = .init(8);
const absent_radius: BaseUnit = .init(12);
const absent_border: BaseUnit = .init(2);
/// Sheet pixels of the absent-side slot kept free around its label.
const absent_label_room = 8;
const detail_zoom_target: BaseUnit = .init(120);
// The context around an edit is measured in CSS pixels and cut from the
// capture in device pixels, so a denser capture keeps the same content around
// an edit, and a wider sheet does not add more.
/// Context kept around an edit.
const base_context = CssPx.init(20);
const edge_trim_divisor = 32;
/// Farthest an edge extends to recover a cut line.
const context_search = CssPx.init(48);
/// How far an edge extends for an edit at least as wide as its slot.
const wide_crop_context = CssPx.init(24);
// Require a band of empty paint: a single blank column can be between letters.
const text_row_gap = CssPx.init(3);
const text_column_gap = CssPx.init(24);
// Words and list summaries can extend farther sideways than a line is tall.
const text_column_search = CssPx.init(360);

/// Plans both detail crops at the largest common zoom that fits their slots.
pub fn cropPair(pair: value.Pair, boxes: std.EnumArray(value.Side, ?PixelRect), detail_x: std.EnumArray(value.Side, usize), y: usize, slot_width: usize, pane_layout: PaneLayout, scale: Scale) std.EnumArray(value.Side, ?Crop) {
    const inset = pane_layout.toSheet(detail_inset);
    const available: value.Size = .{ .width = slot_width - 2 * inset, .height = pane_layout.toSheet(max_crop_height) - 2 * inset };
    const target = pane_layout.toSheet(detail_zoom_target);
    var zoom: Zoom = .{ .numerator = target };
    var sources: std.EnumArray(value.Side, ?PixelRect) = .initFill(null);
    for (std.enums.values(value.Side), boxes.values, &sources.values) |side, box, *source| {
        const image = pair.get(side);
        const region = box orelse continue;
        const long = @max(region.width, region.height);
        const bounds = cropBounds(image, region, slot_width, scale);
        source.* = bounds;
        // A checked region is never empty, so long is positive.
        zoom = zoom.limitedBy(@divCeil(target, long), 1).fit(bounds, available);
    }
    // Keep integer enlargement so text and edges stay crisp.
    if (zoom.numerator >= zoom.denominator) zoom = .{ .numerator = @divFloor(zoom.numerator, zoom.denominator) };
    var crops: std.EnumArray(value.Side, ?Crop) = .initFill(null);
    for (&crops.values, sources.values, detail_x.values) |*crop, side_source, side_x| {
        if (side_source) |source| crop.* = zoom.apply(source, side_x + inset, y + inset);
    }
    return crops;
}

/// Returns a close-up crop's sheet height with its border above and below.
pub fn framedHeight(crop: Crop, pane_layout: PaneLayout) usize {
    return crop.target.height + 2 * pane_layout.toSheet(detail_border);
}

/// Draws the detail crop, or its absent-side label in the slot, on one row.
/// The slot is passed by pointer because passing it by value grew the Linux
/// musl CLIs; see PR #100.
pub fn drawDetail(line: Line, detail_crop: ?Crop, image: Image, slot: *const SheetRect, mark: Mark, pane_layout: PaneLayout) void {
    if (detail_crop) |crop| {
        const border = pane_layout.toSheet(detail_border);
        const rect = crop.target.outset(border);
        if (!rect.containsRow(line.y)) return;
        drawCrop(line, crop, image);
        line.stroke(rect, pane_layout.toSheet(detail_radius), border, mark.tint());
    } else {
        line.stroke(slot.*, pane_layout.toSheet(absent_radius), pane_layout.toSheet(absent_border), outline_gray);
        const label = copy.not_on_side;
        const size = absentLabelSize(slot.width, pane_layout);
        line.text(slot.x + @divFloor(slot.width -| textWidth(.regular, size, label), 2), slot.y + @divFloor(slot.height - Face.regular.height(size), 2), label, .regular, size, muted);
    }
}

/// Draws one row of a mapped crop without allocating pixels.
pub fn drawCrop(line: Line, crop: Crop, image: Image) void {
    if (!crop.target.containsRow(line.y)) return;
    const output = line.pixels[crop.target.x..][0..crop.target.width];
    cropRow(crop, image, line.y - crop.target.y, output);
}

/// Converts a CSS distance into whole device pixels, truncated as the
/// comparison's thresholds are, at least one and at most the image's longer
/// side, beyond which no distance in the image matters.
pub fn toWholeDevice(scale: Scale, distance: CssPx, image: Image) usize {
    const longest: f64 = @floatFromInt(@max(image.width, image.height));
    return @max(1, @as(usize, @intFromFloat(@min(scale.toDevice(distance), longest))));
}

// The absent-side label's size: the caption size, shrunk to fit a slot
// `slot_width` sheet pixels wide, measured at the size it is drawn at.
fn absentLabelSize(slot_width: usize, pane_layout: PaneLayout) usize {
    const largest = pane_layout.toSheet(geometry.caption_size);
    return @max(1, @min(largest, @divFloor(largest * (slot_width -| absent_label_room), textWidth(.regular, largest, copy.not_on_side))));
}

fn cropRow(crop: Crop, image: Image, y: usize, output: []Pixel) void {
    const first_y = crop.sourceAt(.row, y);
    if (crop.source.width <= crop.target.width and crop.source.height <= crop.target.height) {
        const source = image.rowRun(first_y, .{ .x = crop.source.x, .width = crop.source.width });
        if (source.len == output.len) {
            @memcpy(output, source);
        } else {
            for (output, 0..) |*pixel, x| pixel.* = source[geometry.sampleAt(x, source.len, output.len)];
        }
        return;
    }
    const end_y = @max(first_y + 1, crop.sourceAt(.row, y + 1));
    var first_x = crop.source.x;
    for (output, 0..) |*pixel, x| {
        const edge_x = crop.sourceAt(.column, x + 1);
        const end_x = @max(first_x + 1, edge_x);
        var totals: @Vector(4, u32) = @splat(0);
        for (first_y..end_y) |source_y| {
            for (image.row(source_y)[first_x..end_x]) |p| totals += @as(@Vector(4, u8), p);
        }
        const count: u32 = @intCast((end_x - first_x) * (end_y - first_y));
        pixel.* = @as(@Vector(4, u8), @intCast(value.divRound(totals, @as(@Vector(4, u32), @splat(count)))));
        first_x = edge_x;
    }
}

// Snap to a nearby band of empty paint, extending first and trimming only
// when the band can be reached without crossing the edited rectangle.
fn growContext(image: Image, initial: PixelRect, edit: PixelRect, reach: Reach) PixelRect {
    var grown = initial;
    setCropAxis(.row, image, &grown, initial, edit, reach);
    setCropAxis(.column, image, &grown, initial, edit, reach);
    // A newly included column can contain ink on a previously clear edge.
    if (grown.x != initial.x or grown.width != initial.width) setCropAxis(.row, image, &grown, initial, edit, reach);
    return grown;
}

// Moves both of grown's edges along axis to the nearest band of empty paint,
// searching across grown as it stands. A comptime axis measured smaller; see
// PR #119.
fn setCropAxis(comptime axis: Axis, image: Image, grown: *PixelRect, initial: PixelRect, edit: PixelRect, reach: Reach) void {
    const initial_first, const initial_end = axis.extent(initial);
    const edit_first, const edit_end = axis.extent(edit);
    const first = backgroundEdge(axis, .lower, image, grown.*, initial_first, edit_first, reach);
    const end = backgroundEdge(axis, .higher, image, grown.*, initial_end - 1, edit_end - 1, reach) + 1;
    switch (axis) {
        .row => {
            grown.y = first;
            grown.height = end - first;
        },
        .column => {
            grown.x = first;
            grown.width = end - first;
        },
    }
}

// Share the search between all four edges of the crop.
fn backgroundEdge(axis: Axis, direction: Direction, image: Image, cut: PixelRect, edge: usize, edit_edge: usize, reach: Reach) usize {
    const extent, const along = switch (axis) {
        .row => .{ image.height, reach.row },
        .column => .{ image.width, reach.column },
    };
    const distance = along.distance;
    const gap = along.gap;
    const lower = direction == .lower;
    const available = if (lower) edge else extent - 1 - edge;
    for ([_]bool{ false, true }) |trim| {
        const limit = if (trim) (if (lower) edit_edge - edge else edge - edit_edge) else @min(distance, available);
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
    const first, const end = trimmedAcross(cut, .row);
    const pixels = image.row(at)[first..end];
    for (pixels[1..]) |pixel| {
        if (!value.samePixel(pixels[0], pixel)) return false;
    }
    return true;
}

// Returns the first and end of cut across a probe moving along axis, less
// 1/edge_trim_divisor of that length at each end.
fn trimmedAcross(cut: PixelRect, axis: Axis) [2]usize {
    const first, const end = axis.other().extent(cut);
    const trim = @divFloor(end - first, edge_trim_divisor);
    return .{ first + trim, end - trim };
}

/// Grows a box by CSS-pixel context for a close-up drawn into a slot `slot_width`
/// sheet pixels wide.
fn cropBounds(image: Image, box: PixelRect, slot_width: usize, scale: Scale) PixelRect {
    // The box lies in the image, so the clipped context keeps it.
    const source = box.outset(toWholeDevice(scale, base_context, image)).intersect(geometry.wholeImage(image.size())).?;
    // An edit at least as wide as its slot is drawn at or below its own size
    // and needs less surrounding paint. Skip a nearby partial line before it
    // makes the whole crop smaller to read.
    const search = if (box.width >= slot_width) wide_crop_context else context_search;
    return growContext(image, source, box, .init(scale, search, image));
}

fn singleCrop(image: Image, box: PixelRect, slot_width: usize, pane_layout: PaneLayout) Crop {
    return cropPair(.{ .before = image, .after = image }, .init(.{ .before = box, .after = null }), .initFill(0), 0, slot_width, pane_layout, .one).get(.before).?;
}

test "paired close-ups render enlarged content at the same zoom" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var before_page = try painters.Canvas.init(180, 130);
    defer before_page.deinit();
    var after_page = try painters.Canvas.init(180, 130);
    defer after_page.deinit();
    const before_box: PixelRect = .{ .x = 40, .y = 40, .width = 30, .height = 12 };
    const after_box: PixelRect = .{ .x = 40, .y = 40, .width = 60, .height = 18 };
    before_page.fill(before_box.x, before_box.y, before_box.width, before_box.height, palette.ink);
    after_page.fill(after_box.x, after_box.y, after_box.width, after_box.height, palette.ink);
    const before = before_page.view;
    const after = after_page.view;
    const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = 100, .zoom = .{ .numerator = 1 } };
    const pair = cropPair(.{ .before = before, .after = after }, .init(.{ .before = before_box, .after = after_box }), .initFill(0), 0, pane_layout.toSheet(max_crop_width), pane_layout, .one);
    const before_crop = pair.get(.before).?;
    const after_crop = pair.get(.after).?;
    try std.testing.expectEqual(before_crop.target.width * after_crop.source.width, after_crop.target.width * before_crop.source.width);
    try std.testing.expectEqual(before_crop.target.height * after_crop.source.height, after_crop.target.height * before_crop.source.height);
    var counts: [2]usize = @splat(0);
    const output = try std.testing.allocator.alloc(Pixel, pane_layout.toSheet(max_crop_width));
    defer std.testing.allocator.free(output);
    for ([_]Crop{ before_crop, after_crop }, [_]Image{ before, after }, [_]PixelRect{ before_box, after_box }, &counts) |crop, image, box, *count| {
        const y = crop.targetAt(.row, box.y - crop.source.y) - crop.target.y;
        cropRow(crop, image, y, output[0..crop.target.width]);
        for (output[0..crop.target.width]) |pixel| count.* += @intFromBool(value.samePixel(pixel, palette.ink));
    }
    try std.testing.expectEqual(after_box.width * counts[0], before_box.width * counts[1]);
    try std.testing.expect(counts[1] > counts[0]);
}

test "close-ups enlarge a tiny edit and average samples when shrinking" {
    const ink = palette.ink;
    const white = palette.white;
    const pixels = [_]Pixel{ ink, white, ink, white };
    const image: Image = .{ .width = 4, .height = 1, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 1, .y = 0, .width = 1, .height = 1 }, pane_layout.toSheet(max_crop_width), pane_layout);
    try std.testing.expect(@divFloor(crop.target.width, crop.source.width) >= 80);
    try std.testing.expectEqual(@divFloor(crop.target.width, crop.source.width), @divFloor(crop.target.height, crop.source.height));

    const down: Crop = .{ .source = .{ .x = 0, .y = 0, .width = 4, .height = 1 }, .target = .{ .x = 0, .y = 0, .width = 2, .height = 1 } };
    var output: [2]Pixel = undefined;
    cropRow(down, image, 0, &output);
    try std.testing.expectEqualSlices(Pixel, &.{ .{ 140, 140, 141, 255 }, .{ 140, 140, 141, 255 } }, &output);
}

test "close-up bounds extend outward to nearby blank rows" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(52, 96);
    defer page.deinit();
    page.fill(20, 10, 1, 11, palette.ink);
    page.fill(20, 64, 1, 9, palette.ink);
    const image = page.view;
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const cut = cropBounds(image, .{ .x = 18, .y = 38, .width = 12, .height = 8 }, pane_layout.toSheet(max_crop_width), .one);
    try std.testing.expectEqual(@as(usize, 9), cut.y);
    try std.testing.expectEqual(@as(usize, 74), cut.bottom());
}
test "a narrow close-up keeps the complete labels above and beside an edit" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(140, 110);
    defer page.deinit();
    // The nominal crop starts inside the first line and cuts the label on the right.
    page.fill(53, 23, 24, 12, palette.ink);
    page.fill(68, 48, 27, 8, palette.ink);
    const image = page.view;
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 62, .y = 50, .width = 6, .height = 5 }, pane_layout.toSheet(.init(90)), pane_layout);
    try std.testing.expect(crop.source.y < 23);
    try std.testing.expect(crop.source.right() > 95);
}

test "detail crop clips the height of a one-pixel-wide source" {
    const height = 2 * @backingInt(max_crop_height);
    const pixels: [height]Pixel = @splat(palette.white);
    const image: Image = .{ .width = 1, .height = height, .pixels = &pixels };
    const pane_layout = PaneLayout.init(image.size(), image.size());
    const crop = singleCrop(image, .{ .x = 0, .y = 0, .width = 1, .height = height }, pane_layout.toSheet(max_crop_width), pane_layout);
    try std.testing.expectEqual(@as(usize, 1), crop.target.width);
    try std.testing.expectEqual(pane_layout.toSheet(max_crop_height) - 2 * pane_layout.toSheet(detail_inset), crop.target.height);
}

test "close-up edges do not stop in a gap between characters" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(160, 110);
    defer page.deinit();
    for ([_]usize{ 36, 43, 50, 57, 64, 71 }) |x| page.fill(x, 20, 5, 13, palette.ink);
    const image = page.view;
    const initial: PixelRect = .{ .x = 55, .y = 27, .width = 50, .height = 50 };
    const edit: PixelRect = .{ .x = 75, .y = 48, .width = 12, .height = 8 };
    const result = growContext(image, initial, edit, .init(.one, context_search, image));
    try std.testing.expect(result.x < 36);
    try std.testing.expect(result.y < 20);
}

test "close-up trims an unattainable text edge while retaining the edit" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(120, 180);
    defer page.deinit();
    // The leading edge starts in ink whose start is beyond the outward reach.
    page.fill(60, 0, 1, 64, palette.ink);
    const image = page.view;
    const initial: PixelRect = .{ .x = 20, .y = 27, .width = 60, .height = 95 };
    const edit: PixelRect = .{ .x = 40, .y = 80, .width = 20, .height = 8 };
    var reach: Reach = .init(.one, context_search, image);
    reach.row.distance = 12;
    reach.column.distance = 12;
    const result = growContext(image, initial, edit, reach);
    try std.testing.expectEqual(@as(usize, 64), result.y);
    try std.testing.expect(result.y <= edit.y);
    try std.testing.expect(result.bottom() >= edit.bottom());
}

test "a close-up's blank band is measured in CSS pixels" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(80, 120);
    defer page.deinit();
    // Ink above the edit with a band of 4 blank rows: 4 CSS pixels at 1x, 2 at 2x.
    page.fill(20, 0, 1, 40, palette.ink);
    page.fill(20, 44, 1, 16, palette.ink);
    const image = page.view;
    const initial: PixelRect = .{ .x = 5, .y = 50, .width = 50, .height = 20 };
    const edit: PixelRect = .{ .x = 10, .y = 52, .width = 30, .height = 6 };
    const snapped = growContext(image, initial, edit, .init(.one, context_search, image));
    try std.testing.expectEqual(@as(usize, 43), snapped.y);
    const dense = growContext(image, initial, edit, .init(.{ .factor = 2 }, context_search, image));
    try std.testing.expectEqual(@as(usize, 0), dense.y);
}

test "a wide close-up keeps a neighboring partial line out of its context" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    var page = try painters.Canvas.init(560, 220);
    defer page.deinit();
    page.fill(180, 113, 1, 40, palette.ink);
    const image = page.view;
    const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = 100, .zoom = .{ .numerator = 1 } };
    const edit: PixelRect = .{ .x = 30, .y = 50, .width = 380, .height = 50 };
    const crop = singleCrop(image, edit, pane_layout.toSheet(max_crop_width), pane_layout);
    try std.testing.expect(crop.source.bottom() >= edit.bottom());
    try std.testing.expect(crop.source.bottom() <= 113);
    try std.testing.expect(crop.target.width <= pane_layout.toSheet(max_crop_width));
}

test "a close-up keeps the same context around the same edit on a wider sheet" {
    const painters = @import("uidiff_test_canvas").Painters(Image);
    const edit: PixelRect = .{ .x = 100, .y = 100, .width = 20, .height = 10 };
    const scale: Scale = .{ .factor = 2 };
    var context: [2]usize = undefined;
    // A 1360-wide capture draws its sheet at a larger UI scale than a 780-wide one.
    for ([_]usize{ 780, 1360 }, &context) |width, *kept| {
        var page = try painters.Canvas.init(width, 800);
        defer page.deinit();
        page.fill(edit.x, edit.y, edit.width, edit.height, palette.ink);
        const image = page.view;
        const pane_layout = PaneLayout.init(image.size(), image.size());
        const crop = cropPair(.{ .before = image, .after = image }, .init(.{ .before = edit, .after = null }), .initFill(0), 0, pane_layout.toSheet(max_crop_width), pane_layout, scale).get(.before).?;
        kept.* = edit.x - crop.source.x;
    }
    try std.testing.expectEqual(context[0], context[1]);
    try std.testing.expectEqual(scale.toDevice(base_context), @as(f64, @floatFromInt(context[0])));
}

test "a column batch agrees with a column-by-column check in both directions" {
    const width = 150;
    const height = 70;
    var pixels: [width * height]Pixel = @splat(palette.white);
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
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

test "the absent label fills a close-up slot at every UI scale" {
    // Past the widest UI scale; the slot and the label scale together.
    for (100..401) |percent| {
        const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = percent, .zoom = .{ .numerator = 1 } };
        const slot_width = pane_layout.toSheet(max_crop_width);
        try std.testing.expectEqual(pane_layout.toSheet(geometry.caption_size), absentLabelSize(slot_width, pane_layout));
    }
}

test "a narrow slot shrinks the absent label measured at its drawn size" {
    const pane_layout: PaneLayout = .{ .arrangement = .side_by_side, .percent = 150, .zoom = .{ .numerator = 1 } };
    try std.testing.expectEqual(@as(usize, 12), absentLabelSize(91, pane_layout));
}

test {
    std.testing.refAllDecls(@This());
}
