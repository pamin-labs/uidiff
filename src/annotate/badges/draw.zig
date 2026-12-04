//! Draws badge faces, outlines and leaders onto one sheet row.

const std = @import("std");
const drawing = @import("../drawing.zig");
const routing = @import("routing.zig");
const value = @import("../../value.zig");
const geometry = @import("../geometry.zig");
const canvas = drawing.canvas;
const text = drawing.text;
const palette = drawing.palette;
const SheetRect = value.SheetRect;
const PaneLayout = geometry.PaneLayout;
const BaseUnit = geometry.BaseUnit;
const Line = canvas.Line;
const roundedColumns = canvas.roundedColumns;
const Badge = @import("../detail.zig").Badge;
const white = palette.white;
const Mark = palette.Mark;
const Pixel = value.Pixel;

/// Width of the badge border.
pub const badge_ring: BaseUnit = .init(3);

/// Gap between a mark's rectangle and its tinted frame.
const frame_outset = 3;

/// Width of the white halo outside a mark's frame.
const halo = 2;

/// Corner radius of a mark's frame.
const frame_radius: BaseUnit = .init(6);

/// Rows a mark's frame and halo reach beyond its rectangle on each side.
pub const mark_overhang = frame_outset + halo;

/// Draws the outward halo and assigned badge on one sheet row. Out of line
/// because inlining measured larger on the x86_64 Linux musl CLI with Zig
/// 0.17.1; see PR #90.
pub noinline fn drawMark(line: Line, box: ?SheetRect, route: Badge, mark: Mark, number: *const text.Text, pane_layout: PaneLayout) void {
    const rect = box orelse return;
    if (route == .linked) drawLeader(line, rect, route.linked, mark.tint());
    drawFrame(line, rect, mark, pane_layout);
    if (route.position()) |where| drawBadge(line, where, mark, number.bytes(), pane_layout);
}

/// Draws the tinted frame and its white halo around a mark on one sheet row.
pub fn drawFrame(line: Line, rect: SheetRect, mark: Mark, pane_layout: PaneLayout) void {
    const width = 2;
    const frame = rect.outset(frame_outset);
    const halo_frame = frame.outset(halo);
    if (!halo_frame.containsRow(line.y)) return;
    const radius = pane_layout.toSheet(frame_radius);
    strokeOutside(line, halo_frame, radius + halo, halo, white, rect);
    strokeOutside(line, frame, radius, width, mark.tint(), rect);
}

/// Draws the visible row of a numbered badge.
pub fn drawBadge(line: Line, bounds: SheetRect, mark: Mark, number: []const u8, pane_layout: PaneLayout) void {
    if (!bounds.containsRow(line.y)) return;
    const outer = @divFloor(bounds.width, 2);
    const ring = @min(pane_layout.toSheet(badge_ring), @divFloor(outer, 3));
    const inner = bounds.inset(ring);
    line.rounded(bounds, outer, white);
    line.rounded(inner, outer - ring, mark.tint());
    line.badgeText(inner, number, white);
}

fn drawLeader(line: Line, mark: SheetRect, badge_box: SheetRect, color: Pixel) void {
    if (routing.Leader.init(mark, badge_box).columns(mark, line.y)) |columns| line.fill(columns.x, columns.end(), color);
}

fn strokeOutside(line: Line, frame: SheetRect, radius: usize, thickness: usize, color: Pixel, protected: SheetRect) void {
    if (!protected.containsRow(line.y)) return line.stroke(frame, radius, thickness, color);
    const outer = roundedColumns(frame, radius, line.y) orelse return;
    const inner = roundedColumns(frame.inset(thickness), radius -| thickness, line.y) orelse value.SheetColumnRange{ .x = protected.x, .width = protected.width };
    // The hole spans both the ring's inside and the protected columns.
    const first = @min(inner.x, protected.x);
    line.fillAround(outer, .{ .x = first, .width = @max(inner.end(), protected.right()) - first }, color);
}

test "a distant badge gets a leader outside the marked pixels" {
    const background: Pixel = .{ 41, 55, 70, 255 };
    var pixels: [360]Pixel = @splat(background);
    const line: Line = .{ .pixels = &pixels, .y = 30 };
    const mark: SheetRect = .{ .x = 20, .y = 20, .width = 30, .height = 20 };
    const badge_box: SheetRect = .{ .x = 258, .y = 10, .width = 40, .height = 40 };
    drawLeader(line, mark, badge_box, white);
    try std.testing.expectEqual(white, pixels[150]);
    try std.testing.expectEqual(background, pixels[49]);
    try std.testing.expectEqual(background, pixels[320]);
}

test {
    std.testing.refAllDecls(@This());
}
