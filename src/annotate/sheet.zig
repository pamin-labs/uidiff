//! Row compositor for the styled comparison sheet.
const std = @import("std");
const drawing = @import("drawing.zig");
const plan = @import("sheet/plan.zig");
const copy = drawing.copy;
const value = @import("../value.zig");
const geometry = @import("geometry.zig");
const palette = drawing.palette;
const text = drawing.text;
const canvas = drawing.canvas;
const detail = @import("detail.zig");
const badges = @import("badges.zig");
const ribbons = @import("ribbons.zig");
const PaneLayout = geometry.PaneLayout;
const BaseUnit = geometry.BaseUnit;
const max_sheet_width = geometry.max_sheet_width;
const overview_caption_gap = geometry.overview_caption_gap;
const page = palette.page;
const ink = palette.ink;
const secondary = palette.secondary;
const muted = palette.muted;
const outline_gray = palette.outline_gray;
const white = palette.white;
const stationary = palette.stationary;
const moved_band = palette.moved_band;
const insert_band = palette.insert_band;
const Line = canvas.Line;
const focus_caption_height = geometry.focus_caption_height;
const focusColumn = geometry.focusColumn;
const Pane = geometry.Pane;
const roundedColumns = canvas.roundedColumns;
const drawDetail = detail.drawDetail;
const drawCrop = detail.drawCrop;
const focusHeaderReach = badges.focusHeaderReach;
const drawBadge = badges.drawBadge;
const drawMark = badges.drawMark;
const drawFrame = badges.drawFrame;
const mark_overhang = badges.mark_overhang;
const overviewReach = badges.overviewReach;
const Allocator = std.mem.Allocator;
const Image = value.Image;
const Size = value.Size;
const Pixel = value.Pixel;
const Region = value.Region;
const Move = value.Move;

/// Checks the minimum sheet dimensions before detail planning.
pub const minimumSize = plan.minimumSize;

/// Failures laying out a styled comparison or allocating its pixels.
pub const RenderError = plan.RenderError;

/// An owned RGBA8 sheet in whole sheet pixels, released by deinit.
pub const Sheet = struct {
    /// Owned RGBA8 pixels in row-major order.
    pixels: []Pixel,
    /// Number of sheet pixels in each row.
    width: usize,
    /// Number of rows in the sheet.
    height: usize,

    /// Releases the pixels with the allocator passed to renderSheet.
    pub fn deinit(self: *Sheet, allocator: Allocator) void {
        value.freeUnfilled(Pixel, allocator, self.pixels);
        self.* = undefined;
    }

    /// Borrows the sheet as an image.
    pub fn image(self: Sheet) Image {
        return .{ .width = self.width, .height = self.height, .pixels = self.pixels };
    }
};

/// A streamed styled sheet. The source images are borrowed.
pub const Rows = struct {
    plan: plan.Plan,

    /// Marks this source as staged for encodeRows: row draws into the
    /// scratch it is handed, so the encoder supplies and buffers that scratch.
    pub const staged = true;

    /// Lays out the sheet before drawing any rows.
    pub fn init(allocator: Allocator, pair: value.Pair, findings: value.Findings) RenderError!Rows {
        return .{ .plan = try plan.Plan.init(allocator, pair, findings) };
    }

    /// Releases the layout's owned metadata.
    pub fn deinit(self: *Rows, allocator: Allocator) void {
        self.plan.deinit(allocator);
        self.* = undefined;
    }

    /// Returns output dimensions in whole sheet pixels.
    pub fn size(self: Rows) Size {
        return self.plan.size;
    }

    /// Reports whether the encoder can represent this sheet losslessly in RGB.
    pub fn isOpaque(self: Rows) bool {
        return self.plan.isOpaque();
    }

    /// Draws one output row into storage supplied by the encoder.
    pub fn row(self: Rows, y: usize, pixels: []Pixel) []const Pixel {
        const sheet_plan = &self.plan;
        const line: Line = .{ .pixels = pixels, .y = y };
        const pane_layout = sheet_plan.pane_layout;
        const before_pane = sheet_plan.panes.get(.before);
        const after_pane = sheet_plan.panes.get(.after);
        const left_x = before_pane.x;
        const labels = sheet_plan.labels;
        const both_panes: value.SheetRect = .{ .x = before_pane.x, .y = before_pane.y, .width = 0, .height = sheet_plan.pane_end - before_pane.y };
        if (pane_layout.arrangement == .panoramic or !both_panes.containsRow(y)) @memset(pixels, page);
        if (y < before_pane.y) {
            const title = labels.title;
            if (title.rows.containsRow(y)) line.text(title.x, title.rows.y, sheet_plan.heading.bytes(), plan.title_face, title.size, ink);
            for (labels.legend) |entry| if (entry) |legend_entry| {
                if (legend_entry.box.containsRow(y)) line.rounded(legend_entry.box, legend_entry.radius, legend_entry.mark.tint());
                const label = legend_entry.label;
                if (label.rows.containsRow(y)) line.text(label.x, label.rows.y, legend_entry.mark.name(), plan.legend_face, label.size, secondary);
            };
            const caption = sheet_plan.captions.bounds.get(.before);
            if (caption.containsRow(y)) line.text(caption.x, caption.y, copy.before, plan.pane_caption_face, sheet_plan.captions.size, secondary);
        } else if (pane_layout.arrangement == .side_by_side and both_panes.containsRow(y)) {
            line.fill(0, left_x, page);
            line.fill(after_pane.right(), pixels.len, page);
            ribbons.drawGutter(line, y - before_pane.y, pane_layout, sheet_plan.panes, sheet_plan.ribbons);
        }
        const caption = sheet_plan.captions.bounds.get(.after);
        if (caption.containsRow(y)) line.text(caption.x, caption.y, copy.after, plan.pane_caption_face, sheet_plan.captions.size, secondary);
        if (nearPane(y, both_panes, pane_layout)) {
            for (&sheet_plan.sources.values, &sheet_plan.panes.values) |*source, rect| {
                if (pane_layout.arrangement == .side_by_side or nearPane(y, rect, pane_layout)) drawPane(line, source, rect, pane_layout);
            }
        }
        const badge_reach = overviewReach(pane_layout);
        if (y + badge_reach >= before_pane.y and y < sheet_plan.pane_end + badge_reach) {
            // Revealed content sits under the regions' marks.
            for (sheet_plan.revealed) |frame| drawFrame(line, frame, .revealed, pane_layout);
            for (sheet_plan.details) |*region_detail| {
                for (&region_detail.marks.values, &region_detail.badges.values) |mark, location| {
                    drawMark(line, mark, location, region_detail.mark(), &region_detail.number, pane_layout);
                }
            }
        }
        if (sheet_plan.details.len != 0 and y >= sheet_plan.pane_end) {
            const heading = labels.details;
            if (heading.rows.containsRow(y)) {
                const title = if (pane_layout.arrangement == .panoramic) copy.at_full_size else copy.detail_section_title;
                line.text(heading.x, heading.rows.y, title, plan.detail_title_face, heading.size, ink);
            }
            if (pane_layout.arrangement == .panoramic) {
                self.drawFocus(line);
                return pixels;
            }
            for (sheet_plan.details) |*region_detail| {
                const close_ups = region_detail.closeUps();
                const rows = close_ups.rows;
                if (!rows.containsRow(y)) continue;
                const diameter = labels.detail_badge_diameter;
                drawBadge(line, .{ .x = left_x, .y = rows.y, .width = diameter, .height = diameter }, region_detail.mark(), region_detail.number.bytes(), pane_layout);
                line.text(labels.detail_kind_x, rows.y + labels.detail_kind_top, region_detail.mark().name(), plan.detail_kind_face, labels.body_size, secondary);
                for (&close_ups.crops.values, &sheet_plan.sources.values, &sheet_plan.detail_x.values) |crop, *source, x| {
                    const slot: value.SheetRect = .{ .x = x, .y = rows.y, .width = sheet_plan.detail_slot_width, .height = rows.height };
                    drawDetail(line, crop, source.image, &slot, region_detail.mark(), pane_layout);
                }
                break;
            }
        }
        return pixels;
    }

    // Out of line because, with the other annotate drops, inlining it
    // measured larger on the x86_64 Windows and Linux musl CLIs with Zig
    // 0.17.1; see PR #90.
    noinline fn drawFocus(self: Rows, line: Line) void {
        const sheet_plan = &self.plan;
        const badge_reach = focusHeaderReach(sheet_plan.pane_layout) -| focus_caption_height;
        const caption_size = sheet_plan.pane_layout.toSheet(geometry.caption_size);
        for (sheet_plan.focuses, 0..) |*focus, index| {
            // A badge placed above a short crop can extend into the gap
            // before the caption, and the crop outline and mark frames extend
            // past the crop's bottom. Unused merge entries have zero height.
            const rows = focus.rows;
            if (rows.height == 0 or line.y + badge_reach < rows.y or line.y >= rows.end() + focus_reach_below) continue;
            for (std.enums.values(value.Side)) |side| {
                const x = focusColumn(sheet_plan.pane_layout, side);
                const caption = focus.captions.getPtrConst(side);
                line.text(x, rows.y, caption.bytes(), text.caption_face, caption_size, secondary);
                if (focus.crops.get(side)) |crop| {
                    drawCrop(line, crop, sheet_plan.sources.getPtrConst(side).image);
                    line.stroke(crop.target.outset(crop_outline_outset), 2, crop_outline_outset, outline_gray);
                } else {
                    line.text(x, rows.y + focus_caption_height, copy.not_on_side, text.caption_face, caption_size, muted);
                }
            }
            for (sheet_plan.details) |*region_detail| {
                const shown = region_detail.focusMarks();
                if (shown.focus != index) continue;
                for (shown.marks.values, shown.badges.values) |mark, location| {
                    drawMark(line, mark, location, region_detail.mark(), &region_detail.number, sheet_plan.pane_layout);
                }
            }
            return;
        }
    }
};

/// How far each pane shadow tone spreads beyond the pane, outermost first;
/// palette.pane_shadow holds their tones.
const pane_shadow_spreads = [_]BaseUnit{ .init(8), .init(5), .init(2) };

/// How far the pane shadow drops below the pane.
const pane_shadow_drop: BaseUnit = .init(4);

/// Corner radius of a pane preview.
const pane_radius: BaseUnit = .init(16);

/// Rows beyond a pane's corner radius that drawPane keeps off its fast path,
/// since the dropped shadow's corners reach past the radius.
const pane_shadow_corner_reach: BaseUnit = .init(5);

/// Rows a focus crop's outline draws beyond the crop on each side.
const crop_outline_outset = 1;

/// Rows below a focus window's crops that its outline and mark frames reach.
const focus_reach_below = @max(crop_outline_outset, mark_overhang);

/// Renders the same rows as the streaming sheet for in-memory consumers.
pub fn render(allocator: Allocator, pair: value.Pair, findings: value.Findings) RenderError!Sheet {
    var rows = try Rows.init(allocator, pair, findings);
    defer rows.deinit(allocator);
    const size = rows.size();
    // Rows.row draws every pixel of the row it is given, so the storage
    // is not filled first. Plan.init refuses a size whose pixelCount is
    // null (checkSize), so the unwrap holds.
    const pixels = try value.allocUnfilled(Pixel, allocator, size.pixelCount().?);
    for (0..size.height) |y| _ = rows.row(y, pixels[y * size.width ..][0..size.width]);
    return .{ .pixels = pixels, .width = size.width, .height = size.height };
}

/// Reports whether a row is within the pane shadow's spread above the pane
/// or the outermost shadow drawPane draws below it.
fn nearPane(y: usize, pane: value.SheetRect, pane_layout: PaneLayout) bool {
    return y + pane_layout.toSheet(pane_shadow_spreads[0]) >= pane.y and y < paneShadow(pane, pane_shadow_spreads[0], pane_layout).bottom();
}

/// The rectangle one pane shadow tone covers: the pane spread by spread and
/// dropped by pane_shadow_drop, each scaled on its own.
fn paneShadow(pane: value.SheetRect, spread: BaseUnit, pane_layout: PaneLayout) value.SheetRect {
    var shadow = pane.outset(pane_layout.toSheet(spread));
    shadow.y += pane_layout.toSheet(pane_shadow_drop);
    return shadow;
}

/// Copies the visible preview pixels for one row.
fn drawPane(line: Line, pane: *const Pane, rect: value.SheetRect, pane_layout: PaneLayout) void {
    const x = rect.x;
    const y = rect.y;
    const radius = pane_layout.toSheet(pane_radius);
    const reach = pane_layout.toSheet(pane_shadow_corner_reach);
    if (line.y >= y + radius + reach and line.y + radius + reach < rect.bottom()) {
        const right = rect.right();
        var outer = pane_layout.toSheet(pane_shadow_spreads[0]);
        for (pane_shadow_spreads[1..] ++ [_]BaseUnit{.init(0)}, palette.pane_shadow) |inset, tone| {
            const inner = pane_layout.toSheet(inset);
            line.fill(x - outer, x - inner, tone);
            line.fill(right + inner, right + outer, tone);
            outer = inner;
        }
        pane.copy(rect.height, line.y - y, 0, line.pixels[x..right]);
        return;
    }
    const visible = roundedColumns(rect, radius, line.y);
    if (visible) |columns| {
        line.fill(x, columns.x, page);
        line.fill(columns.end(), rect.right(), page);
    } else line.fill(x, rect.right(), page);

    // Layer short bands of softening shadow while leaving the pane interior
    // to its source copy. The extra drawing only touches the perimeter.
    for (pane_shadow_spreads, palette.pane_shadow) |spread, tone| {
        const shadow = paneShadow(rect, spread, pane_layout);
        if (roundedColumns(shadow, radius + pane_layout.toSheet(spread), line.y)) |columns| line.fillAround(columns, visible, tone);
    }
    if (visible) |columns| {
        pane.copy(rect.height, line.y - y, columns.x - x, line.pixels[columns.x..columns.end()]);
    }
}

test "the streaming gutter connects shifted rows and shows the insertion wedge" {
    const allocator = std.testing.allocator;
    const pixels: [32 * 128]Pixel = @splat(white);
    const image: Image = .{ .width = 32, .height = 128, .pixels = &pixels };
    const insert: Region = .{ .number = 1, .after = value.Box.fromPixels(3, 44, 20, 10) };
    const moved: Move = .{ .before = .{ .y = 40, .height = 60 }, .after = .{ .y = 60, .height = 60 }, .columns = .{ .x = 0, .width = 32 } };
    var rows = try Rows.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{insert}, .moves = &.{moved} });
    defer rows.deinit(allocator);
    const storage = try allocator.alloc(Pixel, rows.plan.size.width);
    defer allocator.free(storage);
    const x = rows.plan.panes.get(.before).right();
    const gap = geometry.gutterWidth(rows.plan.panes);
    const in_wedge = rows.row(rows.plan.panes.get(.before).y + rows.plan.pane_layout.toPreview(50), storage);
    try std.testing.expectEqual(moved_band, in_wedge[x + 10]);
    try std.testing.expectEqual(insert_band, in_wedge[x + gap - 10]);
    const fixed = rows.row(rows.plan.panes.get(.before).y + rows.plan.pane_layout.toPreview(125), storage);
    try std.testing.expectEqual(stationary, fixed[x + @divFloor(gap, 2)]);
}

test "revealed content gets a neutral frame on the after pane and a legend entry" {
    const Mark = palette.Mark;
    const allocator = std.testing.allocator;
    const pixels: [64 * 128]Pixel = @splat(white);
    const image: Image = .{ .width = 64, .height = 128, .pixels = &pixels };
    const shown: value.Revealed = .{ .after = .{ .x = 8, .y = 96, .width = 40, .height = 24 } };
    var rows = try Rows.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{}, .revealed = &.{shown} });
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), rows.plan.revealed.len);
    const frame = rows.plan.revealed[0];
    const after = rows.plan.panes.get(.after);
    try std.testing.expect(frame.x >= after.x and frame.bottom() <= after.bottom());
    const legend = rows.plan.labels.legend[@backingInt(Mark.revealed)] orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(Mark.revealed, legend.mark);
    for (rows.plan.labels.legend, 0..) |entry, index| {
        if (index != @backingInt(Mark.revealed)) try std.testing.expectEqual(null, entry);
    }
    const storage = try allocator.alloc(Pixel, rows.plan.size.width);
    defer allocator.free(storage);
    // The frame's left stroke crosses the middle row of the marked rows.
    const line = rows.row(frame.y + @divFloor(frame.height, 2), storage);
    const tint = Mark.revealed.tint();
    var found = false;
    for (line[after.x .. frame.x + 1]) |pixel| found = found or value.samePixel(pixel, tint);
    try std.testing.expect(found);
}

test "panoramic overviews reserve no alignment strip even when rows move" {
    const allocator = std.testing.allocator;
    const pixels: [360 * 120]Pixel = @splat(white);
    const image: Image = .{ .width = 360, .height = 120, .pixels = &pixels };
    const move: Move = .{ .before = .{ .y = 10, .height = 30 }, .after = .{ .y = 60, .height = 30 }, .columns = .{ .x = 0, .width = 360 } };
    var rows = try Rows.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{}, .moves = &.{move} });
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), rows.plan.ribbons.len);
    try std.testing.expectEqual(@as(usize, overview_caption_gap), rows.plan.panes.get(.after).y - rows.plan.panes.get(.before).bottom());
}

test "short and tall strips have bounded previews" {
    for ([_]Size{
        .{ .width = 1, .height = 200 },
        .{ .width = 200, .height = 1 },
        .{ .width = 1, .height = 1000 },
        .{ .width = 2, .height = 3000 },
        .{ .width = 1, .height = 5000 },
        .{ .width = 1, .height = 20000 },
        .{ .width = 3, .height = 60000 },
    }) |source| {
        const size = try plan.minimumSize(source, source);
        try std.testing.expect(size.width <= max_sheet_width);
        try std.testing.expect(size.height < 2000);
        const pane_layout = PaneLayout.init(source, source);
        try std.testing.expect(pane_layout.preview(source).height <= geometry.max_preview_height);
    }
}

test "panoramic focus rows close the crop outline and mark frames below the crop" {
    const allocator = std.testing.allocator;
    const pixels: [360 * 120]Pixel = @splat(white);
    const image: Image = .{ .width = 360, .height = 120, .pixels = &pixels };
    const changed: Region = .{ .number = 1, .before = value.Box.fromPixels(300, 100, 40, 20), .after = value.Box.fromPixels(300, 100, 40, 20) };
    var rows = try Rows.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{changed} });
    defer rows.deinit(allocator);
    const storage = try allocator.alloc(Pixel, rows.plan.size.width);
    defer allocator.free(storage);
    const crop = rows.plan.focuses[0].crops.get(.after).?.target;
    const mark = rows.plan.details[0].focusMarks().marks.get(.after).?;
    try std.testing.expectEqual(crop.bottom(), mark.bottom());
    try std.testing.expectEqual(outline_gray, rows.row(crop.bottom(), storage)[crop.x + 10]);
    const middle = mark.x + @divFloor(mark.width, 2);
    try std.testing.expectEqual(white, rows.row(mark.bottom() + mark_overhang - 1, storage)[middle]);
    try std.testing.expectEqual(page, rows.row(crop.bottom() + focus_reach_below, storage)[middle]);
    // drawFocus draws only the first window a row falls in, so the reach
    // below one window must not meet the next window's badges above it.
    try std.testing.expect(focusHeaderReach(rows.plan.pane_layout) -| focus_caption_height + focus_reach_below <= rows.plan.pane_layout.toSheet(geometry.detail_gap));
}

test "the pane shadow's last row is drawn when its scaled parts round up" {
    const allocator = std.testing.allocator;
    // A 930-pixel square previews at 119%, where toSheet(8) + toSheet(4) exceeds toSheet(12).
    const side = 930;
    const pixels = try allocator.alloc(Pixel, side * side);
    defer allocator.free(pixels);
    @memset(pixels, white);
    const image: Image = .{ .width = side, .height = side, .pixels = pixels };
    var rows = try Rows.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{} });
    defer rows.deinit(allocator);
    const pane_layout = rows.plan.pane_layout;
    try std.testing.expect(pane_layout.toSheet(pane_shadow_spreads[0]) + pane_layout.toSheet(pane_shadow_drop) > pane_layout.toSheet(pane_shadow_spreads[0].plus(pane_shadow_drop)));
    const storage = try allocator.alloc(Pixel, rows.plan.size.width);
    defer allocator.free(storage);
    const pane = rows.plan.panes.get(.before);
    // drawPane offsets the outermost tone by its spread and its drop, each scaled on its own.
    const last = pane.bottom() + pane_layout.toSheet(pane_shadow_spreads[0]) + pane_layout.toSheet(pane_shadow_drop) - 1;
    try std.testing.expectEqual(palette.pane_shadow[0], rows.row(last, storage)[pane.x + @divFloor(pane.width, 2)]);
}

test "every sheet label can be rendered by its named face" {
    const print = std.fmt.comptimePrint;
    const Face = text.Face;
    const Faced = struct { face: Face, labels: []const []const u8 };
    const mark_names = comptime names: {
        var names: [std.enums.values(palette.Mark).len][]const u8 = undefined;
        for (std.enums.values(palette.Mark), &names) |mark, *name| name.* = mark.name();
        const result = names;
        break :names result;
    };
    const faced = [_]Faced{
        .{ .face = plan.title_face, .labels = &.{
            copy.moved,
            print(copy.heading_format, .{ 1, copy.change }),
            print(copy.heading_format, .{ 2, copy.changes }),
            print(copy.moved_heading_format, .{ 1, copy.change, 1, copy.block, copy.down }),
            print(copy.moved_heading_format, .{ 2, copy.changes, 2, copy.blocks, copy.up }),
        } },
        .{ .face = plan.legend_face, .labels = &mark_names },
        .{ .face = plan.pane_caption_face, .labels = &copy.side_names.values },
        .{ .face = plan.detail_title_face, .labels = &.{ copy.detail_section_title, copy.at_full_size } },
        .{ .face = plan.detail_kind_face, .labels = &mark_names },
        .{ .face = text.caption_face, .labels = &.{
            copy.not_on_side,
            print(copy.name_format, .{copy.before}),
            print(copy.focus_format, .{ copy.before, 1234567890, 456 }),
            print(copy.scaled_focus_format, .{ copy.after, 1, 2, 50 }),
        } },
        .{ .face = ribbons.label_face, .labels = &.{ print(copy.positive_shift_format, .{3}), print(copy.shift_format, .{-2}) } },
        .{ .face = canvas.badge_face, .labels = &.{print(copy.number_format, .{1234567890})} },
    };
    for (faced) |entry| for (entry.labels) |label| for (label) |c| {
        try std.testing.expect(text.findGlyph(entry.face, c) != null);
    };
}

test {
    std.testing.refAllDecls(@This());
}
