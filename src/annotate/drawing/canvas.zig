//! Rasterizes shapes and bitmap text one sheet row at a time.
const std = @import("std");
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const text = @import("text.zig");
const SheetRect = value.SheetRect;
const SheetColumnRange = value.SheetColumnRange;
const SheetRowRange = value.SheetRowRange;
const Pixel = value.Pixel;
const Face = text.Face;
const Glyph = text.Glyph;
const glyph = text.glyph;
const advanceWidth = text.advanceWidth;
const max_alpha = text.max_alpha;

/// How glyphRow maps atlas columns to sheet columns: scaled captions round
/// each edge down, fitted digits round it up.
const GlyphMapping = enum { scaled, fitted };

/// One row of a rounded outline: the outer edge's columns and, where the row
/// crosses the outline's inside, the columns it leaves open.
pub const OutlineColumns = struct {
    outer: SheetColumnRange,
    hole: ?SheetColumnRange,
};

/// A row being drawn and its absolute sheet coordinate.
pub const Line = struct {
    pixels: []Pixel,
    y: usize,

    /// Draws the columns from first to end, clipped to this row.
    pub fn fill(self: Line, first: usize, end: usize, color: Pixel) void {
        const clipped_first = @min(first, self.pixels.len);
        const clipped_end = @min(end, self.pixels.len);
        if (clipped_first < clipped_end) @memset(self.pixels[clipped_first..clipped_end], color);
    }

    /// Draws one row of a rounded rectangle.
    pub fn rounded(self: Line, rect: SheetRect, radius: usize, color: Pixel) void {
        const columns = roundedColumns(rect, radius, self.y) orelse return;
        self.fill(columns.x, columns.end(), color);
    }

    /// Draws one row of a rounded outline.
    pub fn stroke(self: Line, rect: SheetRect, radius: usize, thickness: usize, color: Pixel) void {
        const outline = outlineColumns(rect, radius, thickness, self.y) orelse return;
        self.fillAround(outline.outer, outline.hole, color);
    }

    /// Draws the columns of outer that hole leaves uncovered, or all of
    /// outer when there is no hole.
    pub fn fillAround(self: Line, outer: SheetColumnRange, hole: ?SheetColumnRange, color: Pixel) void {
        const inside = hole orelse return self.fill(outer.x, outer.end(), color);
        self.fill(outer.x, @min(inside.x, outer.end()), color);
        self.fill(@max(inside.end(), outer.x), outer.end(), color);
    }

    /// Draws the visible part of a sheet label on this row.
    pub fn text(self: Line, x: usize, top: usize, label: []const u8, face: Face, size: usize, color: Pixel) void {
        if (!(SheetRowRange{ .y = top, .height = face.height(size) }).containsRow(self.y)) return;
        const em = face.em();
        const gy = geometry.sampleAt(self.y - top, em, size);
        var left = x;
        for (label) |c| {
            const g = glyph(face, c);
            if (gy >= g.top and gy - g.top < g.height) {
                self.glyphRow(g, gy - g.top, .scaled, left, size, em, .{ .x = 0, .width = self.pixels.len }, color);
            }
            left += advanceWidth(face, g, size);
        }
    }

    /// Draws centered badge digits clipped to the badge's circle.
    pub fn badgeText(self: Line, inner: SheetRect, number: []const u8, color: Pixel) void {
        if (number.len == 0) return;
        const em = badge_face.em();
        var ink_width = digit_gap * (number.len - 1);
        var ink_height: usize = 0;
        for (number) |digit| {
            const g = glyph(badge_face, digit);
            ink_width += g.width;
            ink_height = @max(ink_height, g.height);
        }
        const size = @min(em, @divFloor((inner.width -| digit_margin) * em, ink_width));
        if (size == 0) return;
        const zoom: geometry.Zoom = .{ .numerator = size, .denominator = em };
        const height = zoom.extent(ink_height);
        const top = inner.y + @divFloor(inner.height - height, 2);
        if (!(SheetRowRange{ .y = top, .height = height }).containsRow(self.y)) return;
        const columns = roundedColumns(inner, @divFloor(inner.width, 2), self.y) orelse return;
        const start = inner.x + @divFloor(inner.width - zoom.scaled(ink_width), 2);
        var pen: usize = 0;
        for (number) |digit| {
            const g = glyph(badge_face, digit);
            const first = start + zoom.scaled(pen);
            const end = start + zoom.scaled(pen + g.width);
            pen += @as(usize, g.width) + digit_gap;
            const glyph_height = zoom.extent(g.height);
            const baseline = top + height;
            if (self.y < baseline - glyph_height or first == end) continue;
            const gy = geometry.sampleAt(self.y - (baseline - glyph_height), g.height, glyph_height);
            self.glyphRow(g, gy, .fitted, first, end - first, g.width, columns, color);
        }
    }

    // Scaled captions retain atlas bearings. Fitted digits use the rounded
    // glyph endpoints as their destination range.
    fn glyphRow(self: Line, g: Glyph, gy: usize, comptime mapping: GlyphMapping, origin: usize, width: usize, denominator: usize, clip: SheetColumnRange, color: Pixel) void {
        for (0..g.width) |gx| {
            const alpha: u16 = g.alpha(gx, gy);
            if (alpha == 0) continue;
            const bearing: usize = if (mapping == .scaled) g.bearing else 0;
            const first = @max(clip.x, origin + toColumn(mapping, (bearing + gx) * width, denominator));
            const end = @min(clip.end(), self.pixels.len, origin + toColumn(mapping, (bearing + gx + 1) * width, denominator));
            if (first >= end) continue;
            for (self.pixels[first..end]) |*pixel| {
                inline for (0..3) |k| pixel[k] = @intCast(value.divRound(@as(u16, pixel[k]) * (max_alpha - alpha) + @as(u16, color[k]) * alpha, max_alpha));
                pixel[3] = 255;
            }
        }
    }
};

/// Face of badge digits, measured and drawn by badgeText.
pub const badge_face: Face = .bold;

/// Atlas columns between two badge digits, measured and drawn alike.
const digit_gap = 2;

/// Sheet columns of a badge's inner disc kept clear beside its digits, both
/// sides together.
const digit_margin = 4;

/// Finds the covered sheet columns of a rounded rectangle on one row. Out of
/// line because inlining measured larger on the x86_64 Windows CLI with Zig
/// 0.17.1; see PR #90.
pub noinline fn roundedColumns(rect: SheetRect, radius: usize, y: usize) ?SheetColumnRange {
    if (!rect.containsRow(y) or rect.width == 0) return null;
    const corner_radius = @min(radius, @divFloor(rect.width, 2), @divFloor(rect.height, 2));
    const distance = @min(y - rect.y, rect.bottom() - 1 - y);
    const dy = corner_radius -| distance;
    const cut = if (dy == 0) 0 else corner_radius - @as(usize, @intFromFloat(@sqrt(@as(f64, @floatFromInt(corner_radius * corner_radius - dy * dy)))));
    return .{ .x = rect.x + cut, .width = rect.width - 2 * cut };
}

/// Finds one row of a rounded outline: the outer edge is rect at radius, the
/// inner edge rect inset by thickness at the radius less thickness.
pub fn outlineColumns(rect: SheetRect, radius: usize, thickness: usize, y: usize) ?OutlineColumns {
    const outer = roundedColumns(rect, radius, y) orelse return null;
    return .{ .outer = outer, .hole = roundedColumns(rect.inset(thickness), radius -| thickness, y) };
}

// Converts an atlas edge, already multiplied by the destination width, to
// a sheet column offset, rounding as the mapping says.
fn toColumn(comptime mapping: GlyphMapping, offset: usize, denominator: usize) usize {
    return switch (mapping) {
        .scaled => @divFloor(offset, denominator),
        .fitted => @divCeil(offset, denominator),
    };
}

test {
    std.testing.refAllDecls(@This());
}
