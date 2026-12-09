//! Sheet and pane geometry and preview sampling.
const std = @import("std");
const value = @import("../value.zig");
const Image = value.Image;
const Size = value.Size;
const Sizes = value.Sizes;
const Pixel = value.Pixel;
const Allocator = std.mem.Allocator;

const PixelRect = value.PixelRect;
const SheetRect = value.SheetRect;
const Axis = value.Axis;
/// Sheet rectangles indexed by source side.
pub const SideRects = std.EnumArray(value.Side, SheetRect);

/// Maps a rectangle of source pixels to a rectangle on the sheet.
pub const Crop = struct {
    source: PixelRect,
    target: SheetRect,

    /// Returns the source column or row at which target position `at` (0 is
    /// the target's first column or row) starts, rounding down. `at` may
    /// equal the target's length, giving the source's end. The target is
    /// nonempty along the axis.
    pub fn sourceAt(self: Crop, axis: Axis, at: usize) usize {
        const first, const source_length, _, const target_length = self.along(axis);
        return first + sampleAt(at, source_length, target_length);
    }

    /// Returns the end of the source columns or rows that the first `end`
    /// target positions cover, rounding up. The target is nonempty along the
    /// axis.
    pub fn sourceEnd(self: Crop, axis: Axis, end: usize) usize {
        const first, const source_length, _, const target_length = self.along(axis);
        return first + @divCeil(end * source_length, target_length);
    }

    /// Returns the target column or row at which source position `at` (0 is
    /// the source's first column or row) starts, rounding down. `at` may
    /// equal the source's length, giving the target's end. The source is
    /// nonempty along the axis.
    pub fn targetAt(self: Crop, axis: Axis, at: usize) usize {
        _, const source_length, const first, const target_length = self.along(axis);
        return first + @divFloor(at * target_length, source_length);
    }

    /// Projects a source rectangle onto the target, clipped to the source:
    /// its first column and row round down, its ends round up. Null when the
    /// rectangle and the source share no pixel. The source is nonempty.
    pub fn project(self: Crop, region: PixelRect) ?SheetRect {
        const shown = region.intersect(self.source) orelse return null;
        const x = self.targetAt(.column, shown.x - self.source.x);
        const y = self.targetAt(.row, shown.y - self.source.y);
        return .{
            .x = x,
            .y = y,
            .width = self.targetEnd(.column, shown.right() - self.source.x) - x,
            .height = self.targetEnd(.row, shown.bottom() - self.source.y) - y,
        };
    }

    /// Returns the end of the target columns or rows that the first `end`
    /// source positions cover, rounding up. The source is nonempty along the
    /// axis.
    fn targetEnd(self: Crop, axis: Axis, end: usize) usize {
        _, const source_length, const first, const target_length = self.along(axis);
        return first + @divCeil(end * target_length, source_length);
    }

    // The source's first index and length, then the target's, along axis.
    fn along(self: Crop, axis: Axis) struct { usize, usize, usize, usize } {
        return switch (axis) {
            .column => .{ self.source.x, self.source.width, self.target.x, self.target.width },
            .row => .{ self.source.y, self.source.height, self.target.y, self.target.height },
        };
    }
};

/// A common source-to-sheet scale, before rounding pane edges to whole pixels.
pub const Zoom = struct {
    numerator: usize,
    denominator: usize = 1,

    /// Scales a source length by the zoom, rounding down.
    pub fn scaled(self: Zoom, length: usize) usize {
        return @divFloor(length * self.numerator, self.denominator);
    }

    /// Lowers the zoom, never raises it, so source scaled by it is no larger
    /// than available on either axis, before apply's one-pixel minimum.
    pub fn fit(self: Zoom, source: PixelRect, available: value.Size) Zoom {
        return self.limitedBy(available.width, source.width).limitedBy(available.height, source.height);
    }

    /// Places source, scaled by the zoom and at least one pixel per axis, at
    /// x and y on the sheet.
    pub fn apply(self: Zoom, source: PixelRect, x: usize, y: usize) Crop {
        return .{
            .source = source,
            .target = .{
                .x = x,
                .y = y,
                .width = self.extent(source.width),
                .height = self.extent(source.height),
            },
        };
    }

    /// Lowers the zoom to numerator over denominator if that is smaller.
    pub fn limitedBy(self: Zoom, numerator: usize, denominator: usize) Zoom {
        if (numerator * self.denominator >= self.numerator * denominator) return self;
        return .{ .numerator = numerator, .denominator = denominator };
    }

    /// Scales a source length by the zoom, rounding down, at least one sheet
    /// pixel.
    pub fn extent(self: Zoom, length: usize) usize {
        return @max(1, self.scaled(length));
    }
};

/// How a sheet arranges its panes and details.
pub const Arrangement = enum {
    /// Panes side by side, each region's close-ups in a detail row.
    side_by_side,
    /// Panes stacked, regions marked on shared focus windows.
    panoramic,
};

/// A sheet length at the base UI scale, where a pane is ui_base_width sheet
/// pixels wide. Only PaneLayout.toSheet turns it into sheet pixels, so a length
/// is scaled exactly once.
pub const BaseUnit = enum(usize) {
    _,

    /// Wraps a length at the base UI scale.
    pub fn init(length: usize) BaseUnit {
        return @fromBackingInt(length);
    }

    /// Adds two base lengths, so their sum is rounded once when scaled.
    pub fn plus(self: BaseUnit, other: BaseUnit) BaseUnit {
        return .init(@backingInt(self) + @backingInt(other));
    }
};

/// Preview scale, UI scale, and pane arrangement for a sheet.
pub const PaneLayout = struct {
    percent: usize,
    /// Scales device pixels to preview pixels.
    zoom: Zoom,
    arrangement: Arrangement,

    /// Chooses the preview scale and pane arrangement from source dimensions.
    pub fn init(sizes: Sizes) PaneLayout {
        const before = sizes.get(.before);
        const after = sizes.get(.after);
        const canvas = value.canvasSize(sizes);
        const source_width = canvas.width;
        // A panoramic capture gets a full-width slot even beside a portrait.
        const panoramic = before.width > panoramic_aspect * before.height or after.width > panoramic_aspect * after.height;
        const shortest = @min(before.width, before.height, after.width, after.height);
        const source_height = canvas.height;
        const limit = max_side_pane_width;
        // Callers pass sizes that passed Size.pixelCount, so no side is zero.
        const fitted = (Zoom{ .numerator = 1 }).limitedBy(limit, source_width).limitedBy(max_preview_height, source_height);
        // A source that fits at 1:1 takes a whole-number zoom of at least 1.
        const zoom: Zoom = if (fitted.numerator < fitted.denominator)
            fitted
        else
            .{ .numerator = @min(@divCeil(min_preview_side, shortest), @divFloor(limit, source_width), @divFloor(max_preview_height, source_height)) };
        const view_width = zoom.extent(source_width);
        return .{
            .percent = if (panoramic) 100 else @min(max_ui_percent, @max(100, value.divRound(view_width * 100, ui_base_width))),
            .zoom = zoom,
            .arrangement = if (panoramic) .panoramic else .side_by_side,
        };
    }

    /// Converts a base UI length into sheet pixels.
    pub fn toSheet(self: PaneLayout, length: BaseUnit) usize {
        return value.divRound(@backingInt(length) * self.percent, 100);
    }

    /// Projects a device coordinate into preview pixels.
    pub fn toPreview(self: PaneLayout, n: usize) usize {
        return self.zoom.scaled(n);
    }

    /// Returns the scaled dimensions of a source pane.
    pub fn preview(self: PaneLayout, size: Size) Size {
        switch (self.arrangement) {
            .side_by_side => return .{ .width = self.zoom.extent(size.width), .height = self.zoom.extent(size.height) },
            .panoramic => {
                const fitted = (Zoom{ .numerator = overview_width, .denominator = size.width }).limitedBy(overview_max_height, size.height);
                return .{ .width = fitted.extent(size.width), .height = fitted.extent(size.height) };
            },
        }
    }

    /// Returns the two overview rectangles in sheet coordinates.
    pub fn panes(self: PaneLayout, sizes: Sizes) SideRects {
        const x = self.toSheet(margin);
        const y = self.toSheet(pane_top);
        const before_pane = paneRect(x, y, self.preview(sizes.get(.before)));
        const after_size = self.preview(sizes.get(.after));
        const after_pane = paneRect(
            if (self.arrangement == .panoramic) x else before_pane.right() + self.gutterFor(before_pane.width, after_size.width),
            if (self.arrangement == .panoramic) before_pane.bottom() + overview_caption_gap else y,
            after_size,
        );
        return .init(.{ .before = before_pane, .after = after_pane });
    }

    fn gutterFor(self: PaneLayout, before: usize, after: usize) usize {
        return @max(min_gutter, @min(self.toSheet(gutter), @divFloor(@min(before, after), 4)));
    }
};

/// A borrowed source image with an optional owned column sampling table. Its
/// preview's size is the pane's rectangle in the plan.
pub const Pane = struct {
    image: Image,
    samples: []const u16,

    /// Builds the optional column sampling table. Release with deinit.
    pub fn init(allocator: Allocator, image: Image, pane_layout: PaneLayout) Allocator.Error!Pane {
        const size = pane_layout.preview(image.size());
        if (size.width == image.width) return .{ .image = image, .samples = &.{} };
        // Every sample is a column below image.width <= max_extent.
        comptime std.debug.assert(value.max_extent - 1 <= std.math.maxInt(u16));
        const samples = try allocator.alloc(u16, size.width);
        for (samples, 0..) |*x, i| x.* = @intCast(sampleAt(i, image.width, size.width));
        return .{ .image = image, .samples = samples };
    }

    /// Releases only the sampling table.
    pub fn deinit(self: *Pane, allocator: Allocator) void {
        allocator.free(self.samples);
        self.* = undefined;
    }

    /// Reports whether the preview's source has full alpha coverage.
    pub fn isOpaque(self: Pane) bool {
        return self.image.isOpaque();
    }

    /// Copies visible pixels from row y of a preview preview_height rows tall
    /// into caller-owned storage.
    pub fn copy(self: Pane, preview_height: usize, y: usize, x: usize, dest: []Pixel) void {
        const source = self.image.row(sampleAt(y, self.image.height, preview_height));
        if (self.samples.len == 0) {
            @memcpy(dest, source[x..][0..dest.len]);
        } else {
            for (dest, self.samples[x..][0..dest.len]) |*pixel, source_x| pixel.* = source[source_x];
        }
    }
};

/// Outer margin around the sheet.
pub const margin: BaseUnit = .init(48);

/// Sheet row where the overview begins.
const pane_top: BaseUnit = .init(182);

/// Preferred width of the alignment gutter.
const gutter: BaseUnit = .init(160);

/// Narrowest alignment gutter, in sheet pixels.
pub const min_gutter = 48;

/// Tallest preview a pane scales a source down to, in sheet pixels.
pub const max_preview_height = 1600;

/// Largest supported styled sheet width in pixels.
pub const max_sheet_width = 3200;

/// How many times its height a side's width must exceed for the sheet to
/// stack the panes as panoramic.
const panoramic_aspect = 2;

/// Maximum width of a panoramic overview, in sheet pixels.
pub const overview_width = 2400;

const overview_max_height = 240;

const max_side_pane_width = 1360;

/// Pane width the base UI lengths are drawn for; a wider pane scales them up.
const ui_base_width = 780;

/// Largest UI scale, in percent, however wide the pane.
const max_ui_percent = 205;

/// Shortest preview side targeted by integer enlargement.
pub const min_preview_side = 320;

/// Vertical separation between stacked panoramic panes.
pub const overview_caption_gap = 64;

const focus_gap = 40;

/// Width reserved for one pane of a panoramic focus row: the two slots and
/// the gap between them fill the overview width exactly.
pub const focus_slot_width = @divExact(overview_width - focus_gap, 2);

/// Space reserved above a focus crop for its caption.
pub const focus_caption_height = 36;

/// Body size for focus captions and absent-side notices.
pub const caption_size: BaseUnit = .init(22);

/// Vertical space between consecutive detail rows.
pub const detail_gap: BaseUnit = .init(30);

/// Widest a close-up may be: a detail slot's width before the plan scales it.
pub const max_crop_width: BaseUnit = .init(360);

/// Returns the row past the lower of the two panes.
pub fn panesEnd(panes: SideRects) usize {
    return @max(panes.get(.before).bottom(), panes.get(.after).bottom());
}

/// Returns the column past the pane that reaches further right.
pub fn panesRight(panes: SideRects) usize {
    return @max(panes.get(.before).right(), panes.get(.after).right());
}

/// Returns the columns between side-by-side panes, where the after pane
/// starts right of the before pane.
pub fn gutterWidth(panes: SideRects) usize {
    return panes.get(.after).x - panes.get(.before).right();
}

/// Returns the source index at which target position `at` starts when
/// source_length pixels are drawn over target_length, rounding down: the one
/// sampling rule of panes, close-ups, leader checks and glyph rows. `at` may
/// equal target_length, giving source_length. target_length is positive.
pub fn sampleAt(at: usize, source_length: usize, target_length: usize) usize {
    return @divFloor(at * source_length, target_length);
}

/// Returns the sheet row height rows below top, or SheetTooLarge when that
/// passes the tallest image a sheet may be. The detail and focus rows grow
/// with the regions an input brings, so each of them adds through here.
pub fn sheetAdd(top: usize, height: usize) error{SheetTooLarge}!usize {
    const end = std.math.add(usize, top, height) catch return error.SheetTooLarge;
    if (end > value.max_extent) return error.SheetTooLarge;
    return end;
}

/// Returns the left sheet coordinate for a focus column.
pub fn focusColumn(pane_layout: PaneLayout, side: value.Side) usize {
    return pane_layout.toSheet(margin) + @as(usize, @backingInt(side)) * (focus_slot_width + focus_gap);
}

/// Returns the rectangle covering a whole image of the given size.
pub fn wholeImage(size: Size) PixelRect {
    return .{ .x = 0, .y = 0, .width = size.width, .height = size.height };
}

/// Returns the crop that draws a whole image of the given size over a pane.
pub fn paneCrop(size: Size, pane: SheetRect) Crop {
    return .{ .source = wholeImage(size), .target = pane };
}

/// Projects a source rectangle onto a pane showing the complete image.
pub fn offsetMark(box: ?PixelRect, pane: SheetRect, size: Size) ?SheetRect {
    // A whole image passed Image.valid, so the crop's source is nonempty.
    return paneCrop(size, pane).project(box orelse return null);
}

/// Converts a box that passed Region.check to whole pixels. Out of line
/// because inlining measured larger on the x86_64 Linux musl CLI with Zig
/// 0.17.1; see PR #90.
pub noinline fn sourceRect(box: ?value.Box) ?PixelRect {
    return (box orelse return null).wholePixels();
}

/// Creates a sheet rectangle at the supplied position and size.
fn paneRect(x: usize, y: usize, size: Size) SheetRect {
    return .{ .x = x, .y = y, .width = size.width, .height = size.height };
}

test "stacked overviews fit both axes at a single scale" {
    const cases = [_]struct { sources: [2]Size, previews: [2]Size }{
        .{
            .sources = .{ .{ .width = 3440, .height = 1440 }, .{ .width = 1000, .height = 400 } },
            .previews = .{ .{ .width = 573, .height = 240 }, .{ .width = 600, .height = 240 } },
        },
        .{
            .sources = .{ .{ .width = 1000, .height = 400 }, .{ .width = 800, .height = 1000 } },
            .previews = .{ .{ .width = 600, .height = 240 }, .{ .width = 192, .height = 240 } },
        },
        .{
            .sources = .{ .{ .width = 1, .height = 20_000 }, .{ .width = 20_000, .height = 1 } },
            .previews = .{ .{ .width = 1, .height = 240 }, .{ .width = 2400, .height = 1 } },
        },
    };
    for (cases) |case| {
        const pane_layout = PaneLayout.init(.init(.{ .before = case.sources[0], .after = case.sources[1] }));
        try std.testing.expect(pane_layout.arrangement == .panoramic);
        for (case.sources, case.previews) |source, expected| {
            try std.testing.expectEqual(expected, pane_layout.preview(source));
        }
    }
}

test "sheetAdd refuses rows past the tallest sheet" {
    try std.testing.expectEqual(value.max_extent, try sheetAdd(value.max_extent - 1, 1));
    try std.testing.expectError(error.SheetTooLarge, sheetAdd(value.max_extent, 1));
    try std.testing.expectError(error.SheetTooLarge, sheetAdd(1, std.math.maxInt(usize)));
}

test {
    std.testing.refAllDecls(@This());
}
