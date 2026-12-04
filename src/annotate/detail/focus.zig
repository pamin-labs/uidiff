//! Paired focus crops and their layout.
const std = @import("std");
const drawing = @import("../drawing.zig");
const copy = drawing.copy;
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const text = drawing.text;
const crops = @import("crops.zig");
const PixelRect = value.PixelRect;
const focus_slot_width = geometry.focus_slot_width;
const focus_caption_height = geometry.focus_caption_height;
const detail_gap = geometry.detail_gap;
const focusColumn = geometry.focusColumn;
const sourceRect = geometry.sourceRect;
const Text = text.Text;
const Crop = geometry.Crop;
const Zoom = geometry.Zoom;
const Detail = @import("types.zig").Detail;
const Image = value.Image;
const CssPx = value.CssPx;
const Scale = value.Scale;

/// A grouped pair of source windows and their planned sheet crops.
pub const Focus = struct {
    windows: std.EnumArray(value.Side, ?PixelRect),
    crops: std.EnumArray(value.Side, ?Crop) = .initFill(null),
    captions: std.EnumArray(value.Side, Text) = .initFill(.{}),
    /// The sheet rows of the captions and crops; empty for a window merged
    /// into another.
    rows: value.SheetRowRange = .{ .y = 0, .height = 0 },
};

// Measured in CSS pixels like a close-up's context, so a denser capture keeps
// the same content around a region.
const horizontal_context = CssPx.init(200);
const vertical_context = CssPx.init(120);
/// A capture at most this tall is shown whole.
const full_height_limit = CssPx.init(480);
/// Least height of a focus row's crop area, kept when neither side shows a crop.
const min_focus_height = 32;

/// Finds a source window with CSS-pixel context around a reported region in
/// a capture at scale.
pub fn focusWindow(box: ?PixelRect, image: Image, scale: Scale) ?PixelRect {
    const source = box orelse return null;
    const horizontal = crops.toWholeDevice(scale, horizontal_context, image);
    const vertical = crops.toWholeDevice(scale, vertical_context, image);
    var around = value.outsetAxes(source, horizontal, vertical);
    if (image.height <= crops.toWholeDevice(scale, full_height_limit, image)) {
        around.y = 0;
        around.height = image.height;
    }
    return around.intersect(geometry.wholeImage(image.size()));
}

/// Merges focus windows until no two overlap on either side and lays out the
/// focus rows. Asserts every detail is shown on a focus.
pub fn layoutFocus(details: []Detail, focuses: []Focus, start: usize, pane_layout: geometry.PaneLayout) error{SheetTooLarge}!usize {
    // A merged window can overlap one that none of its parts did, so merge
    // again until a pass merges nothing. Each merging pass leaves at least
    // one group fewer, so at most focuses.len - 1 passes merge.
    var merging_passes: usize = 0;
    while (mergeOverlappingOnce(details, focuses)) {
        merging_passes += 1;
        std.debug.assert(merging_passes < focuses.len);
    }
    for (details, 0..) |*region_detail, i| region_detail.focusMarksPtr().focus = focusRoot(details, i);
    var top = start;
    for (focuses, details, 0..) |*focus, region_detail, index| {
        if (region_detail.focusMarks().focus != index) continue;
        focus.rows.y = top;
        var height: usize = min_focus_height;
        var zoom: Zoom = .{ .numerator = 1 };
        for (focus.windows.values) |window| {
            const source = window orelse continue;
            zoom = zoom.fit(source, .{ .width = focus_slot_width, .height = value.max_extent });
        }
        for (focus.windows.values, &focus.crops.values, &focus.captions.values, copy.side_names.values, std.enums.values(value.Side)) |window, *crop, *caption, name, side| {
            const source = window orelse {
                caption.* = Text.format(copy.name_format, .{name});
                continue;
            };
            const projected = zoom.apply(source, focusColumn(pane_layout, side), top + focus_caption_height);
            crop.* = projected;
            caption.* = if (zoom.numerator == zoom.denominator)
                Text.format(copy.focus_format, .{ name, source.x, source.right() })
            else
                Text.format(copy.scaled_focus_format, .{ name, source.x, source.right(), @max(1, value.divRound(100 * zoom.numerator, zoom.denominator)) });
            height = @max(height, projected.target.height);
        }
        focus.rows.height = focus_caption_height + height;
        top = try geometry.sheetAdd(top, focus.rows.height + pane_layout.toSheet(detail_gap));
    }
    for (details) |*region_detail| {
        const shown = region_detail.focusMarksPtr();
        const focus_crops = focuses[shown.focus].crops;
        for (focus_crops.values, &shown.marks.values, std.enums.values(value.Side)) |maybe_crop, *mark, side| {
            const crop = maybe_crop orelse continue;
            const source = sourceRect(region_detail.region.boxOn(side)) orelse continue;
            // A focus window keeps at least one column and row around a
            // checked, nonempty region box, so the crop's source is nonempty.
            mark.* = crop.project(source);
        }
    }
    return top;
}

/// Merges, in one pass, each unmerged focus into the first earlier unmerged
/// focus whose united windows overlap it, keeping the first region's position
/// in the sheet, and returns whether any merged.
fn mergeOverlappingOnce(details: []Detail, focuses: []Focus) bool {
    var merged = false;
    for (focuses, 0..) |*focus, i| {
        if (details[i].focusMarks().focus != i) continue;
        for (focuses[0..i], 0..) |*prior, j| {
            if (details[j].focusMarks().focus != j) continue;
            if (!windowsOverlap(focus.windows, prior.windows)) continue;
            for (&prior.windows.values, focus.windows.values) |*target, source| target.* = PixelRect.unite(target.*, source);
            details[i].focusMarksPtr().focus = j;
            merged = true;
            break;
        }
    }
    return merged;
}

fn focusRoot(details: []const Detail, index: usize) usize {
    var root = index;
    while (details[root].focusMarks().focus != root) root = details[root].focusMarks().focus;
    return root;
}

fn windowsOverlap(a: std.EnumArray(value.Side, ?PixelRect), b: std.EnumArray(value.Side, ?PixelRect)) bool {
    for (a.values, b.values) |first, second| {
        if (first != null and second != null and first.?.overlaps(second.?)) return true;
    }
    return false;
}

test "a tall source keeps vertical context above and below its box" {
    // focusWindow reads only the image's dimensions.
    const tall = focusWindow(.{ .x = 240, .y = 250, .width = 10, .height = 20 }, .{ .width = 1500, .height = 600, .pixels = &.{} }, .one).?;
    try std.testing.expectEqual(@as(usize, 130), tall.y);
    try std.testing.expectEqual(@as(usize, 260), tall.height);
}

test "a denser capture keeps the same CSS context around a region" {
    const box: PixelRect = .{ .x = 300, .y = 400, .width = 10, .height = 20 };
    const css = focusWindow(box, .{ .width = 1500, .height = 1000, .pixels = &.{} }, .one).?;
    const dense = focusWindow(.{ .x = 600, .y = 800, .width = 20, .height = 40 }, .{ .width = 3000, .height = 2000, .pixels = &.{} }, .{ .factor = 2 }).?;
    try std.testing.expectEqual(PixelRect{ .x = 2 * css.x, .y = 2 * css.y, .width = 2 * css.width, .height = 2 * css.height }, dense);
    // A 2x capture 800 device pixels tall is 400 CSS pixels tall, so it is
    // shown whole as a 1x one would be.
    const short = focusWindow(box, .{ .width = 1500, .height = 800, .pixels = &.{} }, .{ .factor = 2 }).?;
    try std.testing.expectEqual(@as(usize, 0), short.y);
    try std.testing.expectEqual(@as(usize, 800), short.height);
}

test {
    std.testing.refAllDecls(@This());
}
