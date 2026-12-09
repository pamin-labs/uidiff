//! Alignment ribbons between the ordinary sheet panes.
const std = @import("std");
const drawing = @import("drawing.zig");
const copy = drawing.copy;
const value = @import("../value.zig");
const geometry = @import("geometry.zig");
const text = drawing.text;
const canvas = drawing.canvas;
const palette = drawing.palette;
const PaneLayout = geometry.PaneLayout;
const BaseUnit = geometry.BaseUnit;
const Text = text.Text;
const Line = canvas.Line;
const Face = text.Face;
const textWidth = text.textWidth;
const stationary = palette.stationary;
const moved_band = palette.moved_band;
const insert_band = palette.insert_band;
const remove_band = palette.remove_band;
const blue = palette.blue;
const Move = value.Move;
const Region = value.Region;
const Pixel = value.Pixel;

/// A move's rows on the preview, the same height on both sides.
const PreviewMove = struct {
    before: value.SheetRowRange,
    after: value.SheetRowRange,

    /// Returns the upper copy's first row.
    fn first(self: PreviewMove) usize {
        return @min(self.before.y, self.after.y);
    }

    /// Returns the row past the lower copy's last row.
    fn end(self: PreviewMove) usize {
        // Both copies have one height, so the lower copy is the later row
        // and that height; a select between the copies measured larger;
        // see PR #87.
        const lower: value.SheetRowRange = .{ .y = @max(self.before.y, self.after.y), .height = self.before.height };
        return lower.end();
    }

    /// Returns how many rows the copies' first rows are apart.
    fn shift(self: PreviewMove) usize {
        return value.shift(self.before.y, self.after.y);
    }

    /// Reports whether the rows moved down.
    fn down(self: PreviewMove) bool {
        return self.after.y > self.before.y;
    }

    /// Maps the half-open columns near to far, counted from the gutter edge
    /// the ribbon leaves, to gutter columns: from the left for a move down,
    /// mirrored from the right for one up. Mapping the result again gives the
    /// input back.
    fn gutterColumns(self: PreviewMove, near: usize, far: usize, width: usize) value.SheetColumnRange {
        return .{ .x = if (self.down()) near else width - far, .width = far - near };
    }
};

/// Where a ribbon's shift label is drawn: the sheet rows it spans and its
/// column from the gutter's left edge.
const LabelPlace = struct { rows: value.SheetRowRange, column: usize };

/// One projected move, its label and where it is drawn, and the optional
/// inserted or removed wedge.
pub const Ribbon = struct { move: PreviewMove, label: Text, place: ?LabelPlace, wedge_top: ?usize };

/// What a shift label needs: its text width, its line height and the space
/// kept clear on either side.
const LabelBox = struct { width: usize, height: usize, margin: usize };

/// Ribbon label text size.
const label_size: BaseUnit = .init(20);
/// Ribbon label face, measured by labelBox and drawn by drawGutter.
pub const label_face: Face = .bold;
/// Space kept clear on either side of a ribbon label.
const label_margin: BaseUnit = .init(8);

/// Projects a device move into sheet rows, dropping subpixel shifts.
pub fn previewMove(move: Move, pane_layout: PaneLayout) ?PreviewMove {
    const before_y = pane_layout.toPreview(move.before.y);
    const after_y = pane_layout.toPreview(move.after.y);
    const height = @min(
        pane_layout.toPreview(move.before.end()) - before_y,
        pane_layout.toPreview(move.after.end()) - after_y,
    );
    if (height == 0 or before_y == after_y) return null;
    return .{
        .before = .{ .y = before_y, .height = height },
        .after = .{ .y = after_y, .height = height },
    };
}

/// Orders ribbons by the last sheet row they may draw.
pub fn earlierRibbonEnd(_: void, a: Ribbon, b: Ribbon) bool {
    return ribbonEnd(a) < ribbonEnd(b);
}

/// Finds the source row where the insert or removal meets the ribbon: an
/// insert on the after side for a move down, else a removal on the before side.
/// The regions passed Region.check.
pub fn wedgeTop(regions: []const Region, move: Move) ?usize {
    const side: value.Side = if (move.displacement() > 0) .after else .before;
    const low = @min(move.before.y, move.after.y);
    const high = @max(move.before.y, move.after.y);
    const reach_top = low -| move.shift();
    for (regions) |region| {
        if (value.soleSide(region.kind()) != side) continue;
        const rect = geometry.sourceRect(region.boxOn(side)) orelse continue;
        // A box that shares a row with rows reach_top up to high counts.
        if (value.extentsOverlap(value.Axis.row.extent(rect), .{ reach_top, high })) return @max(reach_top, @min(low, rect.y));
    }
    return null;
}

/// Places each ribbon's shift label once, in the gutter between the panes.
/// The ribbons are in end order; a label whose rows an earlier ribbon draws
/// is dropped, since the gutter draws one ribbon per row.
pub fn placeLabels(ribbons: []Ribbon, pane_layout: PaneLayout, panes: geometry.SideRects) void {
    if (ribbons.len == 0) return;
    std.debug.assert(pane_layout.arrangement == .side_by_side);
    const width = geometry.gutterWidth(panes);
    for (ribbons, 0..) |*ribbon, index| {
        ribbon.place = labelPlace(ribbon.move, width, labelBox(pane_layout, ribbon.label.bytes()));
        if (ribbon.place) |place| {
            if (drawnBefore(ribbons[0..index], place.rows)) ribbon.place = null;
        }
    }
}

/// Composites alignment ribbons between the panes on the line's row, which
/// must not be above the before pane.
pub fn drawGutter(line: Line, pane_layout: PaneLayout, panes: geometry.SideRects, ribbons: []const Ribbon) void {
    const before_pane = panes.get(.before);
    std.debug.assert(line.y >= before_pane.y);
    // Preview moves and wedge tops count rows from the before pane's top.
    const y = line.y - before_pane.y;
    const x = before_pane.right();
    const width = geometry.gutterWidth(panes);
    line.fill(x, x + width, stationary);
    for (ribbons[firstEndingAfter(ribbons, y)..]) |ribbon| {
        const move = ribbon.move;
        const low = move.first();
        if (!ribbonRows(ribbon).containsRow(y)) continue;
        // A move down inserts rows on the after side; one up removes them.
        const wedge = if (move.down()) insert_band else remove_band;
        const shift = move.shift();
        if (y >= low) {
            const local = y - low;
            const right = edgeColumn(local + 1, shift, width);
            fillGutter(line, x, move.gutterColumns(edgeColumn((local + 1) -| move.before.height, shift, width), right, width), moved_band);
            if (ribbon.wedge_top != null) fillGutter(line, x, move.gutterColumns(right, width, width), wedge);
        } else if (ribbon.wedge_top) |top| {
            fillGutter(line, x, move.gutterColumns(edgeColumn(low - y, low - top, width), width, width), wedge);
        }
        if (ribbon.place) |place| {
            const rows = place.rows;
            if (rows.containsRow(y)) line.text(x + place.column, before_pane.y + rows.y, ribbon.label.bytes(), label_face, pane_layout.toSheet(label_size), blue);
        }
        return;
    }
    const before_height = before_pane.height;
    const after_height = panes.get(.after).height;
    const overlap = @min(before_height, after_height);
    if (y >= overlap and before_height != after_height) {
        const height_difference = @max(before_height, after_height) - overlap;
        const tail_width = @divFloor((height_difference - (y - overlap)) * width, height_difference);
        if (after_height > before_height) {
            line.fill(x + width - tail_width, x + width, insert_band);
        } else {
            line.fill(x, x + tail_width, remove_band);
        }
    }
}

// Measures a shift label at the ribbon label size, with the space kept
// clear beside it.
fn labelBox(pane_layout: PaneLayout, label: []const u8) LabelBox {
    const body = pane_layout.toSheet(label_size);
    return .{
        .width = textWidth(label_face, body, label),
        .height = label_face.height(body),
        .margin = pane_layout.toSheet(label_margin),
    };
}

/// Places a move's shift label inside its ribbon when the ribbon holds it,
/// else between the gutter edge and the leading edge, away from the wedge,
/// sliding down until the leading edge leaves room. Null only when the label
/// would leave the rows the ribbon spans or is wider than the gutter.
fn labelPlace(move: PreviewMove, width: usize, box: LabelBox) ?LabelPlace {
    const place = findLabelPlace(move, width, box) orelse return null;
    std.debug.assert(place.column >= box.margin);
    std.debug.assert(place.column + box.width + box.margin <= width);
    return place;
}

fn findLabelPlace(move: PreviewMove, width: usize, box: LabelBox) ?LabelPlace {
    const low = move.first();
    const shift = move.shift();
    const height = move.before.height;
    std.debug.assert(shift > 0);
    std.debug.assert(width > 1);
    std.debug.assert(box.width > 0);
    const ribbon_height = shift + height;
    if (ribbon_height < box.height) return null;
    const centered = @divFloor(ribbon_height - box.height, 2);
    // A single signed value leaves space on either side of the ribbon.
    if (height >= box.height) {
        const first = edgeColumn((centered + box.height) -| height, shift, width);
        const end = edgeColumn(centered + 1, shift, width);
        if (end >= first + box.width + 2 * box.margin) {
            const left = move.gutterColumns(first, end, width).x;
            return .{ .rows = .{ .y = low + centered, .height = box.height }, .column = left + @divFloor(end - first - box.width, 2) };
        }
    }
    // The wedge lies past the leading edge, so the label keeps to its near
    // side, from the first row whose leading edge clears the label and margins.
    const room = box.width + 2 * box.margin;
    if (room > width) return null;
    // room <= width keeps the first clearing row at or above the ribbon's
    // last leading-edge row.
    const clearing = @divFloor((room - 1) * shift, width - 1);
    std.debug.assert(clearing <= shift);
    const local = @max(centered, clearing);
    if (local + box.height > ribbon_height) return null;
    const first = edgeColumn(local + 1, shift, width) - box.margin - box.width;
    return .{ .rows = .{ .y = low + local, .height = box.height }, .column = move.gutterColumns(first, first + box.width, width).x };
}

// Reports whether any of the earlier ribbons, in end order, draws one of the
// rows. Only those ending below the rows' top can, so the scan starts at the
// first of them. It is quadratic in one column's ribbons at worst; their
// count is the moves a comparison reports, bounded by its rows.
fn drawnBefore(earlier: []const Ribbon, rows: value.SheetRowRange) bool {
    for (earlier[firstEndingAfter(earlier, rows.y)..]) |ribbon| {
        const drawn = ribbonRows(ribbon);
        if (value.extentsOverlap(.{ drawn.y, drawn.end() }, .{ rows.y, rows.end() })) return true;
    }
    return false;
}

// The index of the first ribbon, in end order, that ends below row y.
fn firstEndingAfter(ribbons: []const Ribbon, y: usize) usize {
    return std.sort.partitionPoint(Ribbon, ribbons, y, endsBy);
}

fn endsBy(y: usize, ribbon: Ribbon) bool {
    return ribbonEnd(ribbon) <= y;
}

// The rows a ribbon draws: from its wedge's top, or its move's first row
// without a wedge, to its move's end. Assumes a wedge's top is never below
// its move's end (planRibbons previews a source row at most the move's
// first); a safe build traps on the subtraction otherwise.
fn ribbonRows(ribbon: Ribbon) value.SheetRowRange {
    const first = ribbon.wedge_top orelse ribbon.move.first();
    return .{ .y = first, .height = ribbonEnd(ribbon) - first };
}

fn ribbonEnd(ribbon: Ribbon) usize {
    return ribbon.move.end();
}

fn edgeColumn(height: usize, crossing_height: usize, width: usize) usize {
    if (height > crossing_height) return width;
    // crossing_height, the rows the edge takes to cross the gutter, is
    // positive: a preview move's shift, or the rows a wedge spans.
    return @divCeil(height * (width - 1), crossing_height);
}

// Fills gutter columns on the line; x is the gutter's first sheet column.
fn fillGutter(line: Line, x: usize, columns: value.SheetColumnRange, color: Pixel) void {
    line.fill(x + columns.x, x + columns.end(), color);
}

fn testLabelBox(pane_width: usize, shift: isize) !struct { usize, LabelBox } {
    const size = value.Size{ .width = pane_width, .height = 900 };
    const pane_layout = PaneLayout.init(.initFill(size));
    const label = Text.format(copy.positive_shift_format, .{shift});
    return .{ geometry.gutterWidth(pane_layout.panes(.initFill(size))), labelBox(pane_layout, label.bytes()) };
}

fn testMove(before_y: usize, after_y: usize, height: usize) PreviewMove {
    return .{ .before = .{ .y = before_y, .height = height }, .after = .{ .y = after_y, .height = height } };
}

test "a wedge starts where an insert for a move down or a removal for a move up meets the ribbon" {
    // Down 40 rows from row 100: inserts on the after side, rows 60 up to 140.
    const down: Move = .{ .before = .{ .y = 100, .height = 20 }, .after = .{ .y = 140, .height = 20 }, .columns = .{ .x = 0, .width = 10 } };
    const up: Move = .{ .before = down.after, .after = down.before, .columns = down.columns };
    const shallow: Move = .{ .before = .{ .y = 10, .height = 20 }, .after = .{ .y = 50, .height = 20 }, .columns = down.columns };
    const cases = [_]struct { region: Region, move: Move, wedge_top: ?usize }{
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 70, 4, 4) }, .move = down, .wedge_top = 70 },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 120, 4, 4) }, .move = down, .wedge_top = 100 },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 50, 4, 11) }, .move = down, .wedge_top = 60 },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 139, 4, 4) }, .move = down, .wedge_top = 100 },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 50, 4, 10) }, .move = down, .wedge_top = null },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 140, 4, 4) }, .move = down, .wedge_top = null },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 50, 4, 9) }, .move = down, .wedge_top = null },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 141, 4, 4) }, .move = down, .wedge_top = null },
        .{ .region = .{ .number = 1, .before = .fromPixels(0, 70, 4, 4) }, .move = down, .wedge_top = null },
        .{ .region = .{ .number = 1, .before = .fromPixels(0, 70, 4, 4), .after = .fromPixels(0, 70, 4, 4) }, .move = down, .wedge_top = null },
        // Down 40 rows from row 10: the reach saturates at row 0.
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 0, 4, 4) }, .move = shallow, .wedge_top = 0 },
        .{ .region = .{ .number = 1, .before = .fromPixels(0, 80, 4, 4) }, .move = up, .wedge_top = 80 },
        .{ .region = .{ .number = 1, .after = .fromPixels(0, 80, 4, 4) }, .move = up, .wedge_top = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.wedge_top, wedgeTop(&.{case.region}, case.move));
    }
}

test "a three-digit shift label leaves space at both gutter edges" {
    const size = value.Size{ .width = 400, .height = 500 };
    const pane_layout = PaneLayout.init(.initFill(size));
    const panes = pane_layout.panes(.initFill(size));
    var ribbons = [_]Ribbon{.{
        .move = .{ .before = .{ .y = 120, .height = 250 }, .after = .{ .y = 20, .height = 250 } },
        .label = Text.format(copy.shift_format, .{-100}),
        .place = null,
        .wedge_top = null,
    }};
    placeLabels(&ribbons, pane_layout, panes);
    var pixels: [1024]Pixel = undefined;
    var drawn = false;
    for (20..370) |y| {
        @memset(&pixels, stationary);
        drawGutter(.{ .pixels = &pixels, .y = panes.get(.before).y + y }, pane_layout, panes, &ribbons);
        for (pixels, 0..) |pixel, x| {
            if (!value.samePixel(pixel, blue)) continue;
            drawn = true;
            try std.testing.expect(x >= panes.get(.before).right() + pane_layout.toSheet(label_margin) and x < panes.get(.after).x - pane_layout.toSheet(label_margin));
        }
    }
    try std.testing.expect(drawn);
}

test "a ribbon too short to hold its shift label still draws it" {
    const size = value.Size{ .width = 400, .height = 500 };
    const pane_layout = PaneLayout.init(.initFill(size));
    const panes = pane_layout.panes(.initFill(size));
    var ribbons = [_]Ribbon{.{
        .move = .{ .before = .{ .y = 120, .height = 8 }, .after = .{ .y = 420, .height = 8 } },
        .label = Text.format(copy.positive_shift_format, .{300}),
        .place = null,
        .wedge_top = 0,
    }};
    placeLabels(&ribbons, pane_layout, panes);
    var pixels: [1024]Pixel = undefined;
    var drawn = false;
    for (0..428) |y| {
        @memset(&pixels, stationary);
        drawGutter(.{ .pixels = &pixels, .y = panes.get(.before).y + y }, pane_layout, panes, &ribbons);
        for (pixels) |pixel| drawn = drawn or value.samePixel(pixel, blue);
    }
    try std.testing.expect(drawn);
}

test "a label beside a short ribbon stays off the wedge side and inside the gutter" {
    const width, const box = try testLabelBox(1600, 102);
    const shift = 54;
    // The first row whose leading edge clears the label and both margins.
    var clearing: usize = 0;
    while (edgeColumn(clearing + 1, shift, width) < box.width + 2 * box.margin) clearing += 1;
    const cutoff = clearing + box.height - shift;
    try std.testing.expect(cutoff > 1 and cutoff < box.height);
    const near: usize = 497;
    const far = near + shift;
    for (1..box.height) |height| {
        // A move down, then the same rows moved up.
        for ([_]PreviewMove{ testMove(near, far, height), testMove(far, near, height) }) |move| {
            // A ribbon spanning fewer rows than the label needs beside it has none.
            const place = labelPlace(move, width, box) orelse {
                try std.testing.expect(height < cutoff);
                continue;
            };
            try std.testing.expect(height >= cutoff);
            try std.testing.expect(place.column >= box.margin and place.column + box.width + box.margin <= width);
            // In ribbon columns, the label ends before the leading edge of its first row.
            const end = move.gutterColumns(place.column, place.column + box.width, width).end();
            try std.testing.expect(end + box.margin <= edgeColumn(place.rows.y - near + 1, shift, width));
            try std.testing.expect(place.rows.y + box.height <= far + height);
        }
    }
}

test "a label beside a ribbon keeps the centered row when the leading edge already clears it" {
    const width, const box = try testLabelBox(800, 9);
    const shift = 1000;
    const height = box.height;
    const move = testMove(0, shift, height);
    const centered = @divFloor(shift + height - box.height, 2);
    try std.testing.expect(centered > @divFloor((box.width + 2 * box.margin - 1) * shift, width - 1));
    const place = labelPlace(move, width, box) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(centered, place.rows.y);
    // The band is too narrow at that row, so the label sits beside it.
    try std.testing.expect(place.column + box.width + box.margin <= edgeColumn(centered + 1, shift, width));
}

test "a label wider than the gutter with its margins is not drawn" {
    const width, const box = try testLabelBox(400, 123456);
    try std.testing.expect(box.width + 2 * box.margin > width);
    try std.testing.expectEqual(@as(?LabelPlace, null), labelPlace(testMove(0, 300, 8), width, box));
}

test "a label on rows an earlier-ending ribbon draws is dropped, not torn" {
    const size = value.Size{ .width = 400, .height = 500 };
    const pane_layout = PaneLayout.init(.initFill(size));
    const panes = pane_layout.panes(.initFill(size));
    var ribbons = [_]Ribbon{ .{
        .move = .{ .before = .{ .y = 100, .height = 450 }, .after = .{ .y = 0, .height = 450 } },
        .label = Text.format(copy.shift_format, .{-100}),
        .place = null,
        .wedge_top = null,
    }, .{
        .move = .{ .before = .{ .y = 300, .height = 10 }, .after = .{ .y = 550, .height = 10 } },
        .label = Text.format(copy.positive_shift_format, .{250}),
        .place = null,
        .wedge_top = null,
    } };
    std.sort.heap(Ribbon, &ribbons, {}, earlierRibbonEnd);
    // Alone, the short ribbon's label lands on rows the first ribbon draws.
    placeLabels(ribbons[1..], pane_layout, panes);
    const alone = ribbons[1].place orelse return error.TestUnexpectedResult;
    try std.testing.expect(alone.rows.y < ribbonEnd(ribbons[0]));
    placeLabels(&ribbons, pane_layout, panes);
    try std.testing.expect(ribbons[0].place != null);
    try std.testing.expectEqual(@as(?LabelPlace, null), ribbons[1].place);
}

test "a label on rows only an earlier ribbon's wedge draws is dropped" {
    const size = value.Size{ .width = 400, .height = 500 };
    const pane_layout = PaneLayout.init(.initFill(size));
    const panes = pane_layout.panes(.initFill(size));
    const short: Ribbon = .{
        .move = .{ .before = .{ .y = 300, .height = 10 }, .after = .{ .y = 550, .height = 10 } },
        .label = Text.format(copy.positive_shift_format, .{250}),
        .place = null,
        .wedge_top = null,
    };
    var alone = [_]Ribbon{short};
    placeLabels(&alone, pane_layout, panes);
    const rows = (alone[0].place orelse return error.TestUnexpectedResult).rows;
    // The earlier ribbon's moved rows start below the label; only its wedge
    // reaches up over the label's rows.
    const below = rows.end();
    const earlier: Ribbon = .{
        .move = .{ .before = .{ .y = below, .height = 1 }, .after = .{ .y = below + 1, .height = 1 } },
        .label = Text.format(copy.positive_shift_format, .{1}),
        .place = null,
        .wedge_top = rows.y,
    };
    try std.testing.expect(ribbonEnd(earlier) <= ribbonEnd(short));
    var without_wedge = [_]Ribbon{ earlier, short };
    without_wedge[0].wedge_top = null;
    placeLabels(&without_wedge, pane_layout, panes);
    try std.testing.expect(without_wedge[1].place != null);
    var with_wedge = [_]Ribbon{ earlier, short };
    placeLabels(&with_wedge, pane_layout, panes);
    try std.testing.expectEqual(@as(?LabelPlace, null), with_wedge[1].place);
}

test {
    std.testing.refAllDecls(@This());
}
