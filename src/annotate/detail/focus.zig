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
const mapMark = geometry.mapMark;
const Text = text.Text;
const Crop = geometry.Crop;
const Zoom = crops.Zoom;
const Detail = @import("types.zig").Detail;
const Size = value.Size;

/// A grouped pair of source windows and their planned sheet crops.
pub const Focus = struct {
    windows: std.EnumArray(value.Side, ?PixelRect),
    crops: std.EnumArray(value.Side, ?Crop) = .initFill(null),
    captions: std.EnumArray(value.Side, Text) = .initFill(.{}),
    /// The sheet rows of the captions and crops; empty for a window merged
    /// into another.
    rows: value.SheetRowRange = .{ .y = 0, .height = 0 },
};

const horizontal_context = 200;
const vertical_context = 120;
const full_height_limit = 480;
/// Least height of a focus row's crop area, kept when neither side shows a crop.
const min_focus_height = 32;

/// Finds a source window with context around a reported region.
pub fn focusWindow(box: ?PixelRect, size: Size) ?PixelRect {
    const source = box orelse return null;
    const x = source.x -| horizontal_context;
    const y = if (size.height <= full_height_limit) 0 else source.y -| vertical_context;
    if (x >= size.width or y >= size.height) return null;
    const bottom = if (size.height <= full_height_limit) size.height else @min(size.height, source.bottom() + vertical_context);
    return .{ .x = x, .y = y, .width = @min(size.width, source.right() + horizontal_context) - x, .height = bottom - y };
}

/// Groups overlapping source windows and lays out the focus rows. Asserts
/// every detail is shown on a focus.
pub fn layoutFocus(details: []Detail, focuses: []Focus, start: usize, pane_layout: geometry.PaneLayout) error{SheetTooLarge}!usize {
    // Find connected crop windows on either side. Keep the first region's
    // position in the sheet when merging a group.
    for (focuses, 0..) |focus, i| {
        for (focuses[0..i], 0..) |prior, j| {
            if (!windowsOverlap(focus.windows, prior.windows)) continue;
            const a = focusRoot(details, i);
            const b = focusRoot(details, j);
            details[@max(a, b)].focusMarksPtr().focus = @min(a, b);
        }
    }
    for (details, 0..) |*region_detail, i| {
        const root = focusRoot(details, i);
        region_detail.focusMarksPtr().focus = root;
        if (root == i) continue;
        for (&focuses[root].windows.values, focuses[i].windows.values) |*target, source| target.* = PixelRect.unite(target.*, source);
    }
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
                Text.format(copy.scaled_focus_format, .{ name, source.x, source.right(), @max(1, (100 * zoom.numerator + zoom.denominator / 2) / zoom.denominator) });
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
            mark.* = mapMark(source, crop.source, crop.target);
        }
    }
    return top;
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
    const tall = focusWindow(.{ .x = 240, .y = 250, .width = 10, .height = 20 }, .{ .width = 1500, .height = 600 }).?;
    try std.testing.expectEqual(@as(usize, 130), tall.y);
    try std.testing.expectEqual(@as(usize, 260), tall.height);
}

test {
    std.testing.refAllDecls(@This());
}
