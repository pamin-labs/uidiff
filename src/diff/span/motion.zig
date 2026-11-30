//! Records row and column moves supported by the alignment.
const std = @import("std");
const value = @import("../../value.zig");
const cards = @import("../cards.zig");
const columns = @import("../columns.zig");
const pixel = @import("../pixel.zig");
const rows = @import("../rows.zig");
const Allocator = std.mem.Allocator;
const Scope = @import("../scope.zig").Scope;

const min_column_motion_rows = 4;
const column_motion_scroll_factor = 2;

/// Keeps only column moves with enough displaced content.
pub fn gatherColumnMoves(allocator: Allocator, moves: *std.ArrayList(value.Move), scope: Scope, aligned: rows.Aligned) Allocator.Error!bool {
    const first = moves.items.len;
    try gatherMoves(allocator, moves, scope, aligned.bands);
    var kept = first;
    for (moves.items[first..]) |move| {
        if (move.shift() <= scope.limits.scroll_px or !columnMotion(scope, aligned, move)) continue;
        moves.items[kept] = move;
        kept += 1;
    }
    moves.items.len = kept;
    return kept != first;
}

/// Records aligned rows and expands moves to supported card edges.
pub fn gatherMoves(allocator: Allocator, moves: *std.ArrayList(value.Move), scope: Scope, bands: []const rows.Band) Allocator.Error!void {
    const span = scope.span;
    const first = moves.items.len;
    var previous: ?usize = null;
    for (bands, 0..) |band, i| {
        var height = @min(band.removed, band.inserted);
        if (height == 0 or band.before == band.after) {
            previous = null;
            continue;
        }
        if (i + 1 < bands.len) height += rows.gapBefore(bands, i + 1, scope.pair.before.height, scope.pair.after.height).removed;
        if (previous) |index| {
            const move = &moves.items[index];
            if (move.before.y + move.before.height == band.before and move.after.y + move.after.height == band.after) {
                move.before.height += height;
                move.after.height += height;
                continue;
            }
        }
        previous = moves.items.len;
        try moves.append(allocator, .{
            .before = .{ .y = band.before, .height = height },
            .after = .{ .y = band.after, .height = height },
            .x = span.x,
            .width = span.width,
        });
    }
    var kept = first;
    for (moves.items[first..]) |move| {
        if (columns.blankBand(scope.pair.before, move.before.y, move.before.height, span) and
            columns.blankBand(scope.pair.after, move.after.y, move.after.height, span)) continue;
        var full = move;
        const pitch = move.shift();
        if (cards.enclosingCard(scope.pair.before, span, scope.lane(), move.before.y, cards.CardSearch.motion(span, pitch))) |card| {
            full.x = card.x;
            full.width = card.width;
        }
        moves.items[kept] = full;
        kept += 1;
    }
    moves.items.len = kept;
}

fn columnMotion(scope: Scope, aligned: rows.Aligned, move: value.Move) bool {
    // A matching edge that remains at its old position gives no evidence
    // that the column moved. Require several content rows at the new offset.
    const before = aligned.before;
    const after = aligned.after;
    const minimum: usize = @max(min_column_motion_rows, column_motion_scroll_factor * scope.limits.scroll_px);
    var supported: usize = 0;
    for (0..move.before.height) |i| {
        const before_y = move.before.y + i;
        const after_y = move.after.y + i;
        if (before[before_y] != after[after_y] or (before_y < after.len and before[before_y] == after[before_y]) or columns.blankBand(scope.pair.before, before_y, 1, scope.span)) continue;
        supported += 1;
        if (supported == minimum) return true;
    }
    return false;
}

test "an aligned blank tail contributes no phantom move" {
    const regions = @import("../regions.zig");
    const canvas = @import("uidiff_test_canvas").Painters(value.Image);
    const before = try canvas.Canvas.init(64, 32);
    defer before.deinit();
    const after = try canvas.Canvas.init(64, 64);
    defer after.deinit();
    const span: pixel.ColumnRange = .{ .x = 0, .width = 64 };
    const scope: Scope = .{ .pair = .{ .before = before.view, .after = after.view }, .span = span, .limits = .{ .scroll_px = regions.scrollLimit(.one, std.math.inf(f64)), .local_px = regions.localLimit(4, 20) }, .kind = .{ .whole = span } };
    const band: rows.Band = .{ .before = 26, .after = 58, .removed = 6, .inserted = 6 };
    var moves: std.ArrayList(value.Move) = .empty;
    defer moves.deinit(std.testing.allocator);
    try gatherMoves(std.testing.allocator, &moves, scope, &.{band});
    try std.testing.expectEqual(@as(usize, 0), moves.items.len);
    before.fill(3, 28, 8, 2, canvas.inkShade(70, 4));
    after.fill(3, 60, 8, 2, canvas.inkShade(70, 4));
    try gatherMoves(std.testing.allocator, &moves, scope, &.{band});
    try std.testing.expectEqual(@as(usize, 1), moves.items.len);
}

test {
    std.testing.refAllDecls(@This());
}
