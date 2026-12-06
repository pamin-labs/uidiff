//! Allocates the complete layout for a styled comparison sheet.
const std = @import("std");
const drawing = @import("../drawing.zig");
const copy = drawing.copy;
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const palette = drawing.palette;
const text = drawing.text;
const detail = @import("../detail.zig");
const badges = @import("../badges.zig");
const ribbons = @import("../ribbons.zig");
const SheetRect = value.SheetRect;
const PaneLayout = geometry.PaneLayout;
const BaseUnit = geometry.BaseUnit;
const Pane = geometry.Pane;
const margin = geometry.margin;
const max_sheet_width = geometry.max_sheet_width;
const offsetMark = geometry.offsetMark;
const sourceRect = geometry.sourceRect;
const Mark = palette.Mark;
const Text = text.Text;
const textWidth = text.textWidth;
const Focus = detail.Focus;
const Detail = detail.Detail;
const DetailView = detail.View;
const CloseUps = detail.CloseUps;
const detail_gap = geometry.detail_gap;
const focusWindow = detail.focusWindow;
const layoutFocus = detail.layoutFocus;
const cropPair = detail.cropPair;
const framedHeight = detail.framedHeight;
const max_crop_width = geometry.max_crop_width;
const placeBadges = badges.placeBadges;
const reserveLanes = badges.reserveLanes;
const Ribbon = ribbons.Ribbon;
const previewMove = ribbons.previewMove;
const earlierRibbonEnd = ribbons.earlierRibbonEnd;
const wedgeTop = ribbons.wedgeTop;
const Allocator = std.mem.Allocator;
const Image = value.Image;
const Size = value.Size;
const Region = value.Region;
const Move = value.Move;

/// Invalid images, regions, moves or revealed content, more than max_regions regions, a sheet
/// past the pixel cap, or an allocation failure.
pub const RenderError = Allocator.Error || Image.Invalid || value.Findings.CheckError || error{ SheetTooLarge, TooManyRegions };

/// The pane captions: their size and the bounds measured at it.
const Captions = struct { size: usize, bounds: geometry.SideRects };

/// A line of text: its left column, the sheet rows it covers and its size.
const Label = struct {
    x: usize,
    rows: value.SheetRowRange,
    size: usize,
};

const LegendEntry = struct {
    mark: Mark,
    box: SheetRect,
    radius: usize,
    label: Label,
};

const Labels = struct {
    title: Label,
    legend: [legend_marks.len]?LegendEntry,
    details: Label,
    detail_kind_x: usize,
    /// Rows from a detail row's top to its kind label's top.
    detail_kind_top: usize,
    detail_badge_diameter: usize,
    body_size: usize,
};

const DetailPlacement = struct { pane_layout: PaneLayout, scale: value.Scale, panes: geometry.SideRects, top: usize, slot_width: usize, detail_x: std.EnumArray(value.Side, usize) };
const DetailPlan = struct { details: []Detail, focuses: []Focus, end: usize };
/// The overview panes and the smallest sheet that holds them.
const Overview = struct {
    pane_layout: PaneLayout,
    panes: geometry.SideRects,
    size: Size,
};

/// Owns placements and borrows the source images. Release with deinit.
pub const Plan = struct {
    sources: std.EnumArray(value.Side, Pane),
    details: []Detail,
    focuses: []Focus,
    ribbons: []Ribbon,
    /// Frames of revealed content on the after overview.
    revealed: []SheetRect,
    size: Size,
    pane_layout: PaneLayout,
    panes: geometry.SideRects,
    pane_end: usize,
    detail_slot_width: usize,
    detail_x: std.EnumArray(value.Side, usize),
    captions: Captions,
    labels: Labels,
    heading: Text,

    /// Lays out the sheet and checks that the complete output fits image bounds.
    pub fn init(allocator: Allocator, pair: value.Pair, findings: value.Findings) RenderError!Plan {
        const regions = findings.regions;
        const moves = findings.moves;
        if (!pair.before.valid() or !pair.after.valid()) return error.InvalidImage;
        if (regions.len > value.max_regions) return error.TooManyRegions;
        try findings.check(pair.sizes());
        const overview = try planOverview(pair.before.size(), pair.after.size());
        const pane_layout = overview.pane_layout;
        var size = overview.size;
        var before_pane = try Pane.init(allocator, pair.before, pane_layout);
        errdefer before_pane.deinit(allocator);
        var after_pane = try Pane.init(allocator, pair.after, pane_layout);
        errdefer after_pane.deinit(allocator);
        var panes = overview.panes;
        // Moves panes only sideways and widens the sheet, so the height stays.
        reserveLanes(&panes, &size, pane_layout, pair, regions);
        const pane_end = geometry.panesEnd(panes);
        const before_detail_x = pane_layout.toSheet(margin) + pane_layout.toSheet(detail_label_width);
        const slot_width = pane_layout.toSheet(max_crop_width);
        const after_detail_x = before_detail_x + slot_width + pane_layout.toSheet(crop_gap);
        if (regions.len != 0) size.width = @max(size.width, after_detail_x + slot_width + pane_layout.toSheet(margin));
        const detail_x: std.EnumArray(value.Side, usize) = .init(.{ .before = before_detail_x, .after = after_detail_x });
        const content = try planDetails(allocator, pair, regions, .{
            .pane_layout = pane_layout,
            .scale = findings.scale,
            .panes = panes,
            .top = pane_end + pane_layout.toSheet(detail_header),
            .slot_width = slot_width,
            .detail_x = detail_x,
        });
        const details = content.details;
        const focuses = content.focuses;
        errdefer allocator.free(details);
        errdefer allocator.free(focuses);
        const planned_ribbons = try planRibbons(allocator, moves, regions, pane_layout, panes);
        errdefer allocator.free(planned_ribbons);
        const captions = layoutCaptions(pane_layout, panes, size.width);
        try placeBadges(allocator, details, focuses, pair, &.{
            .panes = panes,
            .size = size,
            .captions = captions.bounds,
            .gutter = if (planned_ribbons.len != 0) .ribbons else .plain,
            .pane_layout = pane_layout,
        });
        if (details.len != 0) size.height = content.end + pane_layout.toSheet(margin) - pane_layout.toSheet(detail_gap);
        try checkSize(size);

        const revealed = try planRevealed(allocator, findings.revealed, panes.get(.after), pair.after.size());
        errdefer allocator.free(revealed);
        var shown: std.EnumSet(Mark) = .empty;
        for (details) |*region_detail| shown.insert(region_detail.mark());
        if (revealed.len != 0) shown.insert(.revealed);
        return .{
            .sources = .init(.{ .before = before_pane, .after = after_pane }),
            .details = details,
            .focuses = focuses,
            .ribbons = planned_ribbons,
            .revealed = revealed,
            .size = size,
            .pane_layout = pane_layout,
            .panes = panes,
            .pane_end = pane_end,
            .detail_slot_width = slot_width,
            .detail_x = detail_x,
            .captions = captions,
            .labels = layoutLabels(pane_layout, panes.get(.before).x, pane_end, shown),
            .heading = buildHeading(regions.len, moves),
        };
    }

    /// Releases the sheet's metadata.
    pub fn deinit(self: *Plan, allocator: Allocator) void {
        self.sources.getPtr(.after).deinit(allocator);
        self.sources.getPtr(.before).deinit(allocator);
        allocator.free(self.ribbons);
        allocator.free(self.revealed);
        allocator.free(self.details);
        allocator.free(self.focuses);
        self.* = undefined;
    }

    /// Reports whether both overview sources can be written without alpha.
    pub fn isOpaque(self: Plan) bool {
        return self.sources.get(.before).isOpaque() and self.sources.get(.after).isOpaque();
    }
};

const detail_label_width: BaseUnit = .init(260);
const detail_header: BaseUnit = .init(82);
const crop_gap: BaseUnit = .init(40);
const min_slot_height: BaseUnit = .init(68);
const caption_gap: BaseUnit = .init(16);
// How far a pane caption's top sits above its pane.
const caption_rise: BaseUnit = .init(48);
const pane_caption_size: BaseUnit = .init(24);
/// Face of the pane captions, measured here and drawn by the compositor.
pub const pane_caption_face: text.Face = .bold;

const legend_marks = std.enums.values(Mark);
const title_size: BaseUnit = .init(34);
/// Face of the sheet title, measured here and drawn by the compositor.
pub const title_face: text.Face = .bold;
/// Face of the legend labels, measured here and drawn by the compositor.
pub const legend_face: text.Face = .regular;
const title_top: BaseUnit = .init(34);
const legend_top: BaseUnit = .init(79);
const swatch_top: BaseUnit = .init(86);
const swatch_size: BaseUnit = .init(22);
const swatch_rounding: BaseUnit = .init(5);
const legend_text_x: BaseUnit = .init(34);
const legend_spacing: BaseUnit = .init(56);
const detail_title_gap: BaseUnit = .init(26);
const detail_title_size: BaseUnit = .init(30);
/// Face of the detail section title, measured here and drawn by the
/// compositor.
pub const detail_title_face: text.Face = .bold;
/// Face of a detail row's kind label, centered here and drawn by the
/// compositor.
pub const detail_kind_face: text.Face = .regular;
const body_size: BaseUnit = .init(24);
const detail_kind_gap: BaseUnit = .init(71);

/// Checks the preview dimensions before allocating sheet details.
pub fn minimumSize(before: Size, after: Size) error{SheetTooLarge}!Size {
    return (try planOverview(before, after)).size;
}

/// Lays out the overview panes and refuses a sheet too large to hold them.
fn planOverview(before: Size, after: Size) error{SheetTooLarge}!Overview {
    if (before.pixelCount() == null or after.pixelCount() == null) return error.SheetTooLarge;
    const pane_layout = PaneLayout.init(before, after);
    const panes = pane_layout.panes(before, after);
    const size: Size = .{
        .width = if (pane_layout.arrangement == .panoramic)
            geometry.overview_width + 2 * pane_layout.toSheet(margin)
        else
            geometry.panesRight(panes) + pane_layout.toSheet(margin),
        .height = geometry.panesEnd(panes) + pane_layout.toSheet(margin),
    };
    try checkSize(size);
    return .{ .pane_layout = pane_layout, .panes = panes, .size = size };
}

/// Refuses a sheet wider than max_sheet_width or with more pixels than an
/// image may hold.
fn checkSize(size: Size) error{SheetTooLarge}!void {
    if (size.width > max_sheet_width or size.pixelCount() == null) return error.SheetTooLarge;
}

fn planDetails(allocator: Allocator, pair: value.Pair, regions: []const Region, placement: DetailPlacement) RenderError!DetailPlan {
    const pane_layout = placement.pane_layout;
    const panes = placement.panes;
    const slot_width = placement.slot_width;
    const details = try allocator.alloc(Detail, regions.len);
    errdefer allocator.free(details);
    var top = placement.top;
    const focuses = try allocator.alloc(Focus, if (pane_layout.arrangement == .panoramic) regions.len else 0);
    errdefer allocator.free(focuses);
    for (regions, details, 0..) |region, *region_detail, index| {
        const before_box = sourceRect(region.before);
        const after_box = sourceRect(region.after);
        const before_mark = offsetMark(before_box, panes.get(.before), pair.before.size());
        const after_mark = offsetMark(after_box, panes.get(.after), pair.after.size());
        const view: DetailView = switch (pane_layout.arrangement) {
            .side_by_side => close_ups: {
                const crops = cropPair(pair, .init(.{ .before = before_box, .after = after_box }), placement.detail_x, top, slot_width, pane_layout, placement.scale);
                const height = @max(pane_layout.toSheet(min_slot_height), if (crops.get(.before)) |crop| framedHeight(crop, pane_layout) else 0, if (crops.get(.after)) |crop| framedHeight(crop, pane_layout) else 0);
                const close_ups: CloseUps = .{ .crops = crops, .rows = .{ .y = top, .height = height } };
                top = try geometry.sheetAdd(top, height + pane_layout.toSheet(detail_gap));
                break :close_ups .{ .side_by_side = close_ups };
            },
            .panoramic => shown: {
                focuses[index] = .{ .windows = .init(.{ .before = focusWindow(before_box orelse after_box, pair.before, placement.scale), .after = focusWindow(after_box orelse before_box, pair.after, placement.scale) }) };
                break :shown .{ .panoramic = .{ .focus = index } };
            },
        };
        region_detail.* = .{
            .region = region,
            .marks = .init(.{ .before = before_mark, .after = after_mark }),
            .number = Text.format(copy.number_format, .{region.number}),
            .view = view,
        };
    }
    if (pane_layout.arrangement == .panoramic) top = try layoutFocus(details, focuses, top, pane_layout);
    return .{ .details = details, .focuses = focuses, .end = top };
}

fn planRibbons(allocator: Allocator, moves: []const Move, regions: []const Region, pane_layout: PaneLayout, panes: geometry.SideRects) RenderError![]Ribbon {
    // A single gutter represents a single vertical path. For independent
    // columns depict the path that covers the most moved pixels.
    var area: usize = 0;
    var widest: ?Move = null;
    for (moves) |move| {
        const weight = move.columns.width *| move.before.height;
        if (weight > area) {
            area = weight;
            widest = move;
        }
    }
    const storage = try allocator.alloc(Ribbon, moves.len);
    errdefer allocator.free(storage);
    var planned_ribbons: std.ArrayList(Ribbon) = .initBuffer(storage);
    if (pane_layout.arrangement == .side_by_side) if (widest) |chosen| {
        for (moves) |move| {
            if (!std.meta.eql(move.columns, chosen.columns)) continue;
            const drawn = previewMove(move, pane_layout) orelse continue;
            const displacement = move.displacement();
            const wedge = wedgeTop(regions, move);
            planned_ribbons.appendAssumeCapacity(.{ .move = drawn, .place = null, .wedge_top = if (wedge) |y| pane_layout.toPreview(y) else null, .label = if (displacement >= 0)
                Text.format(copy.positive_shift_format, .{displacement})
            else
                Text.format(copy.shift_format, .{displacement}) });
        }
    };
    // realloc rather than toOwnedSlice: measured smaller; see PR #112.
    const kept = try allocator.realloc(storage, planned_ribbons.items.len);
    std.sort.heap(Ribbon, kept, {}, earlierRibbonEnd);
    ribbons.placeLabels(kept, pane_layout, panes);
    return kept;
}

fn planRevealed(allocator: Allocator, revealed: []const value.Revealed, pane: SheetRect, size: Size) Allocator.Error![]SheetRect {
    const storage = try allocator.alloc(SheetRect, revealed.len);
    errdefer allocator.free(storage);
    var frames: std.ArrayList(SheetRect) = .initBuffer(storage);
    for (revealed) |content| {
        const frame = offsetMark(content.after, pane, size) orelse continue;
        frames.appendAssumeCapacity(frame);
    }
    // realloc rather than toOwnedSlice, as in planRibbons.
    return allocator.realloc(storage, frames.items.len);
}

fn buildHeading(region_count: usize, moves: []const Move) Text {
    var down: usize = 0;
    for (moves) |move| if (move.displacement() > 0) {
        down += 1;
    };
    const changes = if (region_count == 1) copy.change else copy.changes;
    const blocks = if (moves.len == 1) copy.block else copy.blocks;
    const direction = if (down == moves.len) copy.down else if (down == 0) copy.up else "";
    return if (moves.len == 0) Text.format(copy.heading_format, .{ region_count, changes }) else Text.format(copy.moved_heading_format, .{ region_count, changes, moves.len, blocks, direction });
}

fn layoutLabels(pane_layout: PaneLayout, left: usize, pane_end: usize, shown: std.EnumSet(Mark)) Labels {
    const body = pane_layout.toSheet(body_size);
    const diameter = badges.badgeDiameter(pane_layout);
    var labels: Labels = .{
        .title = buildLabel(left, pane_layout.toSheet(title_top), pane_layout.toSheet(title_size), title_face),
        .legend = @splat(null),
        .details = buildLabel(if (pane_layout.arrangement == .panoramic) pane_layout.toSheet(margin) else left, pane_end + pane_layout.toSheet(detail_title_gap), pane_layout.toSheet(detail_title_size), detail_title_face),
        .detail_kind_x = left + pane_layout.toSheet(detail_kind_gap),
        .detail_kind_top = @divFloor(diameter, 2) - @divFloor(detail_kind_face.height(body), 2),
        .detail_badge_diameter = diameter,
        .body_size = body,
    };
    var x = left;
    const swatch = pane_layout.toSheet(swatch_size);
    for (legend_marks, &labels.legend) |legend_mark, *entry| {
        if (!shown.contains(legend_mark)) continue;
        entry.* = .{
            .mark = legend_mark,
            .box = .{ .x = x, .y = pane_layout.toSheet(swatch_top), .width = swatch, .height = swatch },
            .radius = pane_layout.toSheet(swatch_rounding),
            .label = buildLabel(x + pane_layout.toSheet(legend_text_x), pane_layout.toSheet(legend_top), body, legend_face),
        };
        x += pane_layout.toSheet(legend_spacing) + textWidth(legend_face, body, legend_mark.name());
    }
    return labels;
}

fn buildLabel(x: usize, y: usize, size: usize, face: text.Face) Label {
    return .{ .x = x, .rows = .{ .y = y, .height = face.height(size) }, .size = size };
}

fn layoutCaptions(pane_layout: PaneLayout, panes: geometry.SideRects, width: usize) Captions {
    const available_before = if (pane_layout.arrangement == .panoramic) width - panes.get(.before).x else panes.get(.after).x - panes.get(.before).x -| pane_layout.toSheet(caption_gap);
    const face = pane_caption_face;
    var size = pane_layout.toSheet(pane_caption_size);
    while (size > 1 and (textWidth(face, size, copy.before) > available_before or
        textWidth(face, size, copy.after) > width - panes.get(.after).x)) size -= 1;
    var result: Captions = .{ .size = size, .bounds = undefined };
    for (panes.values, copy.side_names.values, &result.bounds.values) |pane, label, *bounds| {
        bounds.* = .{ .x = pane.x, .y = pane.y - pane_layout.toSheet(caption_rise), .width = textWidth(face, size, label), .height = face.height(size) };
    }
    return result;
}

test "large sources fit their reduced previews" {
    const source: Size = .{ .width = 3000, .height = 22_000 };
    const size = try minimumSize(source, source);
    try std.testing.expect(size.pixelCount() != null);
    try std.testing.expect(size.height < 2000);
}

test "thin tall previews have room for both pane captions" {
    const source: Size = .{ .width = 200, .height = 20_030 };
    const pane_layout = PaneLayout.init(source, source);
    const panes = pane_layout.panes(source, source);
    const sheet = try minimumSize(source, source);
    const captions = layoutCaptions(pane_layout, panes, sheet.width);
    try std.testing.expect(captions.size < pane_layout.toSheet(pane_caption_size));
    try std.testing.expectEqual(captions.bounds.get(.before).height, captions.bounds.get(.after).height);
    try std.testing.expect(captions.bounds.get(.before).right() + pane_layout.toSheet(caption_gap) <= captions.bounds.get(.after).x);
    try std.testing.expect(captions.bounds.get(.after).right() <= sheet.width);
}

test "a top change in a thin preview can use the beside lane" {
    const source: Size = .{ .width = 200, .height = 20_030 };
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(value.Pixel, source.width * source.height);
    defer allocator.free(pixels);
    @memset(pixels, .{ 240, 241, 242, 255 });
    const image: Image = .{ .width = source.width, .height = source.height, .pixels = pixels };
    const mark = value.Box.fromPixels(20, 0, 160, 160);
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{.{ .number = 1, .before = mark, .after = mark }} });
    defer plan.deinit(allocator);
    const edit = plan.details[0].marks.get(.before).?;
    const badge = plan.details[0].badges.get(.before).position().?;
    try std.testing.expect(badge.bottom() > edit.y and badge.y < edit.bottom());
}

test "two stacked badges stay level with their own marks" {
    const size: Size = .{ .width = 320, .height = 520 };
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(value.Pixel, size.width * size.height);
    defer allocator.free(pixels);
    @memset(pixels, .{ 240, 242, 245, 255 });
    const image: Image = .{ .width = size.width, .height = size.height, .pixels = pixels };
    const regions = [_]Region{
        .{ .number = 1, .after = value.Box.fromPixels(280, 80, 25, 30) },
        .{ .number = 2, .after = value.Box.fromPixels(280, 190, 25, 30) },
    };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    for (plan.details) |region_detail| {
        const badge = region_detail.badges.get(.after).position() orelse return error.TestUnexpectedResult;
        const mark = region_detail.marks.get(.after) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(mark.y + @divFloor(mark.height, 2), badge.y + @divFloor(badge.height, 2));
    }
}

test "a badge for a change in the pane corner sits above the pane, clear of its mark" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels: [80 * 80]Pixel = @splat(page);
    const image: Image = .{ .width = 80, .height = 80, .pixels = &pixels };
    const insert: Region = .{ .number = 1, .after = value.Box.fromPixels(0, 0, 4, 4) };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{insert} });
    defer plan.deinit(allocator);
    const bounds = plan.details[0].badges.get(.after).position().?;
    try std.testing.expect(bounds.bottom() <= plan.panes.get(.after).y);
    try std.testing.expect(!bounds.overlaps(plan.details[0].marks.get(.after).?));
}

test "overview and focus badges end on the top edges of their pane and crop" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels: [900 * 12]Pixel = @splat(page);
    const image: Image = .{ .width = 900, .height = 12, .pixels = &pixels };
    const region: Region = .{ .number = 1, .after = value.Box.fromPixels(400, 0, 12, 12) };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{region} });
    defer plan.deinit(allocator);
    const region_detail = plan.details[0];
    const overview = region_detail.badges.get(.after).position().?;
    const focus_badge = region_detail.focusMarks().badges.get(.after).position().?;
    const pane_layout = PaneLayout.init(image.size(), image.size());
    try std.testing.expectEqual(badges.overviewDiameter(pane_layout), overview.width);
    try std.testing.expectEqual(badges.badgeDiameter(pane_layout), focus_badge.width);
    try std.testing.expectEqual(plan.panes.get(.after).y, overview.bottom());
    try std.testing.expectEqual(plan.focuses[0].crops.get(.after).?.target.y, focus_badge.bottom());
}

test "plans refuse invalid caller regions, moves and scales before laying out" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels: [40 * 40]Pixel = @splat(page);
    const image: Image = .{ .width = 40, .height = 40, .pixels = &pixels };
    const pair: value.Pair = .{ .before = image, .after = image };
    var fractional = value.Box.fromPixels(1, 1, 4, 4);
    fractional.width += 0.5;
    const many: [value.max_regions + 1]Region = @splat(.{ .number = 1, .after = value.Box.fromPixels(1, 1, 4, 4) });
    const still: Move = .{ .before = .{ .y = 4, .height = 8 }, .after = .{ .y = 4, .height = 8 }, .columns = .{ .x = 0, .width = 40 } };
    try std.testing.expectError(error.TooManyRegions, Plan.init(allocator, pair, .{ .regions = &many }));
    try std.testing.expectError(error.InvalidRegionBox, Plan.init(allocator, pair, .{ .regions = &.{.{ .number = 1, .after = fractional }} }));
    try std.testing.expectError(error.InvalidMove, Plan.init(allocator, pair, .{ .regions = &.{}, .moves = &.{still} }));
    const changed: Region = .{ .number = 1, .before = value.Box.fromPixels(1, 1, 4, 4), .after = value.Box.fromPixels(1, 1, 4, 4) };
    for ([_]f64{ -1, -std.math.inf(f64), std.math.nan(f64), 0 }) |factor| {
        try std.testing.expectError(error.InvalidScale, Plan.init(allocator, pair, .{ .regions = &.{changed}, .scale = .{ .factor = factor } }));
    }
}

test "edge badges stay near their numbered boxes and avoid all other marks" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, 400 * 300);
    defer allocator.free(pixels);
    @memset(pixels, page);
    const image: Image = .{ .width = 400, .height = 300, .pixels = pixels };
    const boxes = [_]value.Box{
        .fromPixels(0, 0, 4, 4),   .fromPixels(396, 0, 4, 4),   .fromPixels(198, 0, 5, 3),
        .fromPixels(0, 296, 4, 4), .fromPixels(396, 296, 4, 4),
    };
    var regions: [boxes.len]Region = undefined;
    for (&regions, boxes, 1..) |*region, box, i| region.* = .{ .number = i, .before = box, .after = box };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    for (plan.details, 0..) |region_detail, i| {
        const marker = region_detail.badges.get(.after).position().?;
        try std.testing.expect(marker.distanceSquared(region_detail.marks.get(.after).?) <= 144);
        for (plan.details, 0..) |other, j| {
            try std.testing.expect(!marker.overlaps(other.marks.get(.after).?));
            if (i != j) try std.testing.expect(!marker.overlaps(other.badges.get(.after).position().?));
        }
    }
}

test "whole-image wide changes have a badge in both overviews" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels: [900 * 12]Pixel = @splat(page);
    const image: Image = .{ .width = 900, .height = 12, .pixels = &pixels };
    const box = value.Box.fromPixels(0, 0, 900, 12);
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{.{ .number = 1, .before = box, .after = box }} });
    defer plan.deinit(allocator);
    try std.testing.expect(plan.details[0].badges.get(.before).position().?.bottom() <= plan.panes.get(.before).y);
    try std.testing.expect(plan.details[0].badges.get(.after).position().?.bottom() <= plan.panes.get(.after).y);
}

test "edge badges use the gutter margins and the space above the caption" {
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, 400 * 300);
    defer allocator.free(pixels);
    @memset(pixels, .{ 45, 67, 85, 255 });
    const image: Image = .{ .width = 400, .height = 300, .pixels = pixels };
    const regions = [_]Region{
        .{ .number = 1, .before = .fromPixels(0, 145, 5, 10) },
        .{ .number = 2, .before = .fromPixels(395, 130, 5, 10), .after = .fromPixels(395, 130, 5, 10) },
        .{ .number = 3, .after = .fromPixels(220, 0, 10, 8) },
        .{ .number = 4, .before = .fromPixels(195, 145, 10, 10) },
    };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    const left = plan.details[0].badges.get(.before).position().?;
    const gutter_badge = plan.details[1].badges.get(.before).position().?;
    const right = plan.details[1].badges.get(.after).position().?;
    const top = plan.details[2].badges.get(.after).position().?;
    try std.testing.expect(left.right() <= plan.panes.get(.before).x);
    try std.testing.expect(gutter_badge.x >= plan.panes.get(.before).right() and gutter_badge.right() <= plan.panes.get(.after).x);
    try std.testing.expect(right.x >= plan.panes.get(.after).right());
    try std.testing.expect(top.bottom() <= plan.panes.get(.after).y);
    const center = plan.details[3].badges.get(.before).position().?;
    for ([_]SheetRect{ left, gutter_badge, right, top }) |badge_rect| {
        for (plan.panes.values) |pane| try std.testing.expect(!badge_rect.overlaps(pane));
    }
    const center_mark = plan.details[3].marks.get(.before).?;
    try std.testing.expect(center.overlaps(plan.panes.get(.before)));
    try std.testing.expect(!center.overlaps(center_mark));
    try std.testing.expect(center.distanceSquared(center_mark) <= 36);
}

test "panoramic sheets use bounded overviews and merge overlapping focus crops" {
    const overview_caption_gap = geometry.overview_caption_gap;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, 3600 * 300);
    defer allocator.free(pixels);
    const painters = @import("uidiff_test_canvas").Painters(value.Image);
    @memset(pixels, painters.white);
    const image: Image = .{ .width = 3600, .height = 300, .pixels = pixels };
    const regions = [_]Region{
        .{ .number = 1, .before = value.Box.fromPixels(450, 30, 80, 20), .after = value.Box.fromPixels(450, 30, 80, 20) },
        .{ .number = 2, .before = value.Box.fromPixels(900, 185, 80, 20), .after = value.Box.fromPixels(900, 185, 80, 20) },
        .{ .number = 3, .after = value.Box.fromPixels(1600, 40, 1950, 18) },
    };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    try std.testing.expect(plan.size.width <= max_sheet_width);
    try std.testing.expectEqual(@as(usize, geometry.overview_width), plan.panes.get(.before).width);
    try std.testing.expectEqual(@as(usize, 0), plan.panes.get(.after).x - plan.panes.get(.before).x);
    try std.testing.expectEqual(@as(usize, overview_caption_gap), plan.panes.get(.after).y - plan.panes.get(.before).bottom());
    try std.testing.expectEqual(plan.details[0].focusMarks().focus, plan.details[1].focusMarks().focus);
    try std.testing.expect(plan.details[2].focusMarks().focus != plan.details[0].focusMarks().focus);
    const first = plan.focuses[0];
    const before = first.crops.get(.before).?;
    const after = first.crops.get(.after).?;
    try std.testing.expectEqual(@as(usize, 300), before.source.height);
    try std.testing.expectEqual(before.source.width, before.target.width);
    try std.testing.expectEqual(before.source.height, before.target.height);
    try std.testing.expect(after.target.x > before.target.right());
    try std.testing.expectEqualStrings(std.fmt.comptimePrint(copy.focus_format, .{ copy.before, 250, 1180 }), first.captions.get(.before).bytes());
    const shrunk = plan.focuses[2].crops.get(.after).?;
    try std.testing.expectEqual(@as(usize, geometry.focus_slot_width), shrunk.target.width);
    try std.testing.expect(shrunk.target.height < shrunk.source.height);
    for (plan.details) |region_detail| {
        const shown = region_detail.focusMarks();
        if (region_detail.badges.get(.after).position()) |badge| try std.testing.expect(!badge.overlaps(region_detail.marks.get(.after).?));
        if (shown.badges.get(.after).position()) |badge| try std.testing.expect(!badge.overlaps(shown.marks.get(.after).?));
    }
}

test "a merged focus window takes in a window that overlaps only the merge" {
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(value.Pixel, 3000 * 1000);
    defer allocator.free(pixels);
    @memset(pixels, palette.page);
    // Taller than the full-height limit, so each window keeps its own rows.
    const image: Image = .{ .width = 3000, .height = 1000, .pixels = pixels };
    // The windows of a and b overlap. The window of c overlaps neither a's
    // (by columns) nor b's (by rows), only their merged window.
    const a = value.Box.fromPixels(100, 100, 10, 10);
    const b = value.Box.fromPixels(400, 330, 10, 10);
    const c = value.Box.fromPixels(520, 20, 10, 10);
    // In the first order one pass merges all three. In the second, the first
    // pass merges b into a, and only a second pass takes in c.
    const orders = [_][3]value.Box{ .{ a, b, c }, .{ c, a, b } };
    for (orders) |boxes| {
        var regions: [boxes.len]Region = undefined;
        for (&regions, boxes, 1..) |*region, box, number| region.* = .{ .number = number, .before = box, .after = box };
        var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
        defer plan.deinit(allocator);
        for (plan.details) |region_detail| try std.testing.expectEqual(@as(usize, 0), region_detail.focusMarks().focus);
    }
}

test "a focus header badge does not sit over another change's mark" {
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(value.Pixel, 3000 * 1000);
    defer allocator.free(pixels);
    @memset(pixels, palette.page);
    const image: Image = .{ .width = 3000, .height = 1000, .pixels = pixels };
    // A strip at the top edge, and a larger change just below it whose
    // columns hold the strip's. The second change's centered header spot
    // fits between the caption and the first badge, over the strip's mark.
    // Any badge for it passes except one in the header over the strip.
    const boxes = [_]value.Box{ value.Box.fromPixels(2120, 0, 64, 14), value.Box.fromPixels(2113, 32, 84, 89) };
    var regions: [boxes.len]Region = undefined;
    for (&regions, boxes, 1..) |*region, box, number| region.* = .{ .number = number, .before = box, .after = box };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    const strip = plan.details[0].focusMarks();
    const lower = plan.details[1].focusMarks();
    try std.testing.expectEqual(strip.focus, lower.focus);
    for (std.enums.values(value.Side)) |side| {
        const shown = plan.focuses[lower.focus].crops.get(side);
        const position = lower.badges.get(side).position();
        const strip_mark = strip.marks.get(side);
        try std.testing.expect(shown != null and position != null and strip_mark != null);
        const crop = shown.?.target;
        const badge = position.?;
        const columns = value.Axis.column;
        const in_header = badge.bottom() <= crop.y;
        try std.testing.expect(!(in_header and value.extentsOverlap(columns.extent(badge), columns.extent(strip_mark.?))));
    }
}

test "wide removed strips get distinct focus badges and a scaled caption" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, 3800 * 120);
    defer allocator.free(pixels);
    @memset(pixels, page);
    const image: Image = .{ .width = 3800, .height = 120, .pixels = pixels };
    const regions = [_]Region{
        .{ .number = 1, .before = value.Box.fromPixels(100, 4, 3100, 14) },
        .{ .number = 2, .before = value.Box.fromPixels(100, 44, 3100, 14) },
    };
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &regions });
    defer plan.deinit(allocator);
    const first = plan.details[0].focusMarks().badges.get(.before).position().?;
    const second = plan.details[1].focusMarks().badges.get(.before).position().?;
    try std.testing.expect(!first.overlaps(second));
    try std.testing.expect(!first.overlaps(plan.details[1].focusMarks().marks.get(.before).?));
    try std.testing.expect(!second.overlaps(plan.details[0].focusMarks().marks.get(.before).?));
    try std.testing.expectEqualStrings(std.fmt.comptimePrint(copy.scaled_focus_format, .{ copy.before, 0, 3400, 35 }), plan.focuses[0].captions.get(.before).bytes());
}

test "a move too small to draw a ribbon leaves the gutter to badges" {
    const allocator = std.testing.allocator;
    const size: Size = .{ .width = 1400, .height = 800 };
    const pixels = try allocator.alloc(value.Pixel, size.width * size.height);
    defer allocator.free(pixels);
    @memset(pixels, .{ 45, 67, 85, 255 });
    const image: Image = .{ .width = size.width, .height = size.height, .pixels = pixels };
    const pair: value.Pair = .{ .before = image, .after = image };
    // Rows 35 and 36 share preview row 34 at 1360/1400, so the move has no ribbon.
    const small_move: Move = .{ .before = .{ .y = 35, .height = 200 }, .after = .{ .y = 36, .height = 200 }, .columns = .{ .x = 0, .width = size.width } };
    const regions = [_]Region{.{ .number = 1, .before = .fromPixels(1395, 500, 5, 10) }};
    var plain = try Plan.init(allocator, pair, .{ .regions = &regions });
    defer plain.deinit(allocator);
    var moved = try Plan.init(allocator, pair, .{ .regions = &regions, .moves = &.{small_move} });
    defer moved.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), moved.ribbons.len);
    const badge = moved.details[0].badges.get(.before).position().?;
    try std.testing.expect(badge.x >= moved.panes.get(.before).right() and badge.right() <= moved.panes.get(.after).x);
    try std.testing.expectEqual(plain.details[0].badges.get(.before).position().?, badge);
}

test "focus badges use space outside a crop when available" {
    const page = palette.page;
    const Pixel = value.Pixel;
    const allocator = std.testing.allocator;
    const pixels = try allocator.alloc(Pixel, 1600 * 530);
    defer allocator.free(pixels);
    @memset(pixels, page);
    const image: Image = .{ .width = 1600, .height = 530, .pixels = pixels };
    const box = value.Box.fromPixels(1588, 460, 8, 6);
    var plan = try Plan.init(allocator, .{ .before = image, .after = image }, .{ .regions = &.{.{ .number = 1, .before = box, .after = box }} });
    defer plan.deinit(allocator);
    try std.testing.expect(!plan.details[0].focusMarks().badges.get(.before).position().?.overlaps(plan.focuses[0].crops.get(.before).?.target));
}

test {
    std.testing.refAllDecls(@This());
}
